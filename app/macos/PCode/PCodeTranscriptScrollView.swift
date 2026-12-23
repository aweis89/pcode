import AppKit
import Combine
import QuartzCore
import QuickLookUI
import SwiftUI

/// The live counterpart of Jump to bottom, outside the scrollback so it cannot cover text.
struct PCodeTranscriptLatestButton: View {
    let pane: PCodeSessionPane
    @Environment(\.pcodeStripDensity) private var density

    var body: some View {
        Button {
            pane.transcriptScrollView?.jumpToBottomPressed()
        } label: {
            HStack(spacing: 5) {
                PCodeMinimalArcSpinner(primary: .accentColor, secondary: .purple)
                    .frame(width: 12, height: 12)
                Text(density.showsLabels ? "Latest ↓" : "↓").lineLimit(1)
            }
            .fixedSize()
        }
        .buttonStyle(.plain)
        .help("Follow the live transcript")
        .accessibilityLabel("Latest")
    }
}

/// The pane's scroll view is weak and can change without remounting the strip. Read the
/// current one after the SwiftUI update, never a previous mount's queued visibility.
private let pcodeTranscriptLatestChanged = PassthroughSubject<ObjectIdentifier, Never>()

/// Whether `pane`'s transcript has scrolled away from its live end.
struct PCodeTranscriptLatestReader<Content: View>: View {
    let pane: PCodeSessionPane
    @ViewBuilder let content: (Bool) -> Content
    @State private var visible = false

    private func refresh() {
        visible = pane.transcriptScrollView?.showsLatest == true
    }

    var body: some View {
        content(visible)
            .onAppear(perform: refresh)
            .onChange(of: pane.id) { _, _ in refresh() }
            .onReceive(
                pcodeTranscriptLatestChanged.filter { $0 == ObjectIdentifier(pane) }.receive(on: DispatchQueue.main)
            ) { _ in refresh() }
    }
}

/// Shared chrome for the floating transcript navigation controls.
final class PCodeTranscriptNavigationButton: NSButton {
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .inline
        imagePosition = .noImage
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.borderWidth = 1
        let dropShadow = NSShadow()
        dropShadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
        dropShadow.shadowBlurRadius = 6
        dropShadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow = dropShadow
        title = ""
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyTheme(_ theme: PCodeTranscriptTheme) {
        let bg = theme.isDark
            ? theme.background.blended(withFraction: 0.18, of: .white) ?? .windowBackgroundColor
            : theme.background.blended(withFraction: 0.04, of: .black) ?? .windowBackgroundColor
        let border = theme.foreground.withAlphaComponent(theme.isDark ? 0.18 : 0.14)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = bg.cgColor
            layer?.borderColor = border.cgColor
            layer?.shadowColor = NSColor.black.cgColor
        }
        if imagePosition == .imageOnly {
            contentTintColor = theme.foreground
        } else {
            applyTitle(foreground: theme.foreground)
        }
    }

    private func applyTitle(foreground: NSColor) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: foreground,
                .paragraphStyle: style,
            ])
        sizeToFit()
    }
}

/// Non-interactive soft bottom-edge dissolve overlay shown while the smooth-scroll conveyor glides
/// (and, as the Jump-to-bottom scrim, behind that pill so it never sits on legible text).
final class PCodeBottomDissolveView: NSView {
    private let gradientLayer = CAGradientLayer()
    private(set) var isActive = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// `opaqueFrom` is the fraction of the height (from the top) where the fade reaches full strength.
    init(opaqueFrom: CGFloat = 1) {
        super.init(frame: .zero)
        wantsLayer = true
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        gradientLayer.locations = [0, NSNumber(value: Double(min(1, max(0, opaqueFrom))))]
        gradientLayer.opacity = 0
        layer?.addSublayer(gradientLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyTheme(_ theme: PCodeTranscriptTheme) {
        let base = theme.background
        let topColor = base.withAlphaComponent(0.0).cgColor
        let bottomColor = base.withAlphaComponent(0.92).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.colors = [topColor, bottomColor]
        CATransaction.commit()
    }

    func setActive(_ active: Bool) {
        isActive = active
        PCodeMotion.runLayerTransaction(
            animated: true,
            duration: active ? PCodeMotion.microDuration : 0.24,
            timing: PCodeMotion.easeOut
        ) {
            gradientLayer.opacity = active ? 1.0 : 0.0
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        CATransaction.commit()
    }
}

/// The pinned knob barely moves in long transcripts. Run light down its trailing
/// end using the actual glide distance, even when AppKit fades the overlay out.
final class PCodeStreamingThumb: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private var accent = NSColor.controlAccentColor
    private let pitch: CGFloat = 24
    private(set) var phase: CGFloat = 0

    func show(in knob: CGRect, offset: CGFloat, accent: NSColor) {
        let height = min(72, knob.height)
        frame = CGRect(x: knob.midX - 2.5, y: knob.maxY - height, width: 5, height: height)
        self.accent = accent
        phase = (offset / 4).truncatingRemainder(dividingBy: pitch)
        isHidden = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.width / 2
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).addClip()
        accent.setFill()
        bounds.fill()
        NSColor.white.withAlphaComponent(0.8).setFill()
        for y in stride(from: phase - pitch, to: bounds.height, by: pitch) {
            let dash = CGRect(x: 1, y: y, width: bounds.width - 2, height: 9)
            NSBezierPath(roundedRect: dash, xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
}

/// Accumulate sub-point changes across the gesture, not across separate pinches.
struct PCodeTranscriptPinch {
    private var initialSize: Double?
    private var magnification = 0.0

    mutating func update(size: Double, delta: Double, phase: NSEvent.Phase) -> Double {
        if phase.contains(.began) || initialSize == nil {
            initialSize = size
            magnification = 0
        }
        let start = initialSize ?? size
        if phase.contains(.ended) || phase.contains(.cancelled) { initialSize = nil }
        if phase.contains(.cancelled) { return start }
        magnification += delta
        return PCodeTypography.clampSize(start * (1 + magnification))
    }
}

/// A temporary reader above the workspace. Never resize or reparent virtualized rows:
/// dismissing the reader leaves the original scroll position and disclosure state intact.
final class PCodeWorkspacePreview: NSView {
    private weak var previousResponder: NSResponder?
    private weak var preview: QLPreviewView?

    static func dismissActive(in window: NSWindow?) -> Bool {
        guard let overlay = window?.contentView?.subviews.last(where: { $0 is PCodeWorkspacePreview })
            as? PCodeWorkspacePreview else { return false }
        overlay.dismiss()
        return true
    }

    static func show(_ block: NSAttributedString, background: NSColor, from source: NSView) {
        let scroll = NSTextView.scrollableTextView()
        guard let text = scroll.documentView as? NSTextView else { return }
        text.isEditable = false
        text.backgroundColor = background
        text.textContainerInset = NSSize(width: 16, height: 12)
        text.textStorage?.setAttributedString(block)
        present(scroll, from: source, focus: text)
    }

    static func localFile(_ url: URL) -> URL? {
        guard url.isFileURL, (url.host ?? "").isEmpty, url.path.hasPrefix("/"),
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return URL(fileURLWithPath: url.path)
    }

    static func quickLook(_ url: URL, from source: NSView) -> Bool {
        guard let file = localFile(url), source.window != nil,
              let view = QLPreviewView(frame: .zero, style: .normal) else { return false }
        view.previewItem = file as NSURL
        present(view, from: source, focus: view)
        return true
    }

    private static func present(_ content: NSView, from source: NSView, focus: NSView) {
        guard let window = source.window, let root = window.contentView else { return }
        let overlay = PCodeWorkspacePreview(frame: root.convert(window.contentLayoutRect, from: nil))
        overlay.previousResponder = window.firstResponder
        overlay.preview = content as? QLPreviewView
        overlay.autoresizingMask = [.width, .height]
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        let close = NSButton(title: "Done", target: overlay, action: #selector(dismiss))
        close.keyEquivalent = "\u{1b}"
        for child in [content, close] {
            child.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(child)
        }
        NSLayoutConstraint.activate([
            close.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -12),
            close.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 6),
            content.topAnchor.constraint(equalTo: close.bottomAnchor, constant: 6),
            content.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
        ])
        root.addSubview(overlay)
        window.makeFirstResponder(focus)
    }

    override func smartMagnify(with event: NSEvent) { dismiss() }
    override func cancelOperation(_ sender: Any?) { dismiss() }

    @objc private func dismiss() {
        let host = window
        preview?.close()
        removeFromSuperview()
        host?.makeFirstResponder(previousResponder)
    }
}

/// Native `NSScrollView` hosting `PCodeTranscriptDocumentView` with live-scroll observation
/// (without overriding `scrollWheel`, preserving AppKit responsive scrolling), a soft bottom-edge
/// dissolve during conveyor glides, and a floating "Jump to bottom" pill when scrolled up.
final class PCodeTranscriptScrollView: PCodeVirtualizedScrollView {
    let transcriptDocumentView: PCodeTranscriptDocumentView
    let textFinder = NSTextFinder()
    let jumpToBottomButton = PCodeTranscriptNavigationButton()
    let returnToPreviousButton = PCodeTranscriptNavigationButton()
    private let bottomDissolveView = PCodeBottomDissolveView()
    /// Fades the lines under the Jump-to-bottom pill into the background while it shows, so
    /// the pill never sits on top of legible answer text.
    let jumpToBottomScrim = PCodeBottomDissolveView(opaqueFrom: 0.45)
    /// The pill's distance above the bottom inset band, and the scrim's height above it.
    static let jumpToBottomGap: CGFloat = 14
    static let jumpToBottomHeight: CGFloat = 28
    static let jumpToBottomScrimHeight: CGFloat = jumpToBottomGap * 2 + jumpToBottomHeight + 16
    /// The document view wants the pill (scrolled away from the live end).
    private var jumpToBottomWanted = false
    private var composerToastCancellable: AnyCancellable?
    /// A composer toast is showing where the pill sits: the pill steps aside until it goes.
    var isJumpToBottomSuppressed = false {
        didSet {
            guard isJumpToBottomSuppressed != oldValue else { return }
            applyJumpToBottomVisibility()
        }
    }
    let streamingThumb = PCodeStreamingThumb(frame: .zero)

    /// AppKit sees each new block's full height immediately. While following, size the
    /// overlay thumb to the content that has actually glided into view instead. Never
    /// change the document, the clip view, or the reader's scrollable range.
    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        guard clip === contentView, scrollerStyle == .overlay,
              transcriptDocumentView.following.glidesWithGrowth,
              let thumb = verticalScroller, thumb.hitPart == .noPart,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              clip.bounds.height > contentInsets.top + contentInsets.bottom else {
            streamingThumb.isHidden = true
            return
        }
        let height = clip.bounds.height - contentInsets.top - contentInsets.bottom
        let revealed = max(0, clip.bounds.minY + contentInsets.top)
        thumb.knobProportion = height / (height + revealed)
        thumb.doubleValue = 1
        let knob = convert(thumb.rect(for: .knob), from: thumb)
        streamingThumb.show(in: knob, offset: revealed, accent: transcriptDocumentView.theme.accent)
    }
    private var observers: [NSObjectProtocol] = []
    private var windowObservers: [NSObjectProtocol] = []
    private var firstResponderObservation: NSKeyValueObservation?
    private var pendingPaneActiveRefresh: Bool = false
    private var typographyCancellable: AnyCancellable?
    private var preferencesCancellable: AnyCancellable?
    private var autoExpandCancellable: AnyCancellable?
    private var demoteNotesCancellable: AnyCancellable?
    private var foldFinishedWorkCancellable: AnyCancellable?
    private var foldSectionsCancellable: AnyCancellable?

    /// Find searches the rows on display, so finished work unfolds while its bar is up.
    /// `nonisolated` only to match how callers outside the main actor's types read the
    /// superclass's property; AppKit sets it on the main thread.
    nonisolated override var isFindBarVisible: Bool {
        get { MainActor.assumeIsolated { super.isFindBarVisible } }
        set {
            MainActor.assumeIsolated {
                super.isFindBarVisible = newValue
                transcriptDocumentView.isFinding = newValue
                onFindBarChange?(newValue)
            }
        }
    }
    private var promptStyleCancellable: AnyCancellable?
    private var revealEffectCancellable: AnyCancellable?
    /// Whether Settings' Text Reveal toggles drive this transcript (the playground pins its own).
    var followsRevealEffectPreference = true
    private var bottomContentInsetValue: CGFloat = 0
    private var topContentInsetValue: CGFloat = 0
    private var extraBottomScrollPaddingValue: CGFloat = 0
    private var lastClipHeight: CGFloat = 0
    /// How far this view's top edge sat below the window's at the last layout.
    private var lastTopEdgeInWindow: CGFloat?

    private func topEdgeInWindow() -> CGFloat? {
        guard let window else { return nil }
        return window.frame.height - convert(bounds, to: nil).maxY
    }
    /// Optional predicate gating `⌘F`/`⌘G`/`⌘⇧G` so the scroll view never steals shortcuts
    /// from overlays, `/btw` drawer, or the `⌘J` bottom shell.
    var canHandleFindShortcut: (() -> Bool)?
    /// Called as the find bar shows and hides.
    var onFindBarChange: ((Bool) -> Void)?
    /// Whether this pane is currently active (shorthand provider for callers/tests that do not
    /// distinguish visibility from coverage; `paneActivityProvider` takes precedence when set).
    var isPaneActiveProvider: (() -> Bool)?
    /// Full visibility/coverage/activity provider (see `evaluatePaneActivity`).
    /// When set, `PCodeTranscriptScrollView` observes window/responder/visibility changes
    /// and forwards transitions to `transcriptDocumentView.setPaneActive(_:forcePause:)`.
    var paneActivityProvider: (() -> PCodePaneActivity)?
    private var lastPaneActivity: PCodePaneActivity?
    /// Set by the representable before refreshing activity. SwiftUI keeps the transcript
    /// mounted at zero opacity behind Peek's result or a worker; AppKit still sees a visible view.
    var isContentVisible = true {
        didSet {
            guard oldValue != isContentVisible else { return }
            transcriptDocumentView.turnPhaseView?.isHidden = !isContentVisible
            notifyLatestChanged()
        }
    }
    /// What pauses this transcript's bottom-following: focus, or only being covered.
    var pausePolicy: PCodeTranscriptPausePolicy = .focus {
        didSet {
            guard pausePolicy != oldValue else { return }
            refreshPaneActiveState()
        }
    }

    /// The standard activity check for a session pane: visibility, coverage, and `pausePolicy`.
    /// `input` is the pane's composer, which counts as focus inside the pane.
    func evaluatePaneActivity(input: NSView?) -> PCodePaneActivity {
        guard !isHiddenOrHasHiddenAncestor, let window else {
            return PCodePaneActivity(isActive: false, isOnScreen: false, isCovered: false)
        }
        var focusInPane = false
        if let responder = window.firstResponder as? NSView {
            focusInPane = responder === self || responder.isDescendant(of: self)
                || input.map { responder === $0 || responder.isDescendant(of: $0) } ?? false
        }
        let hasAppModal = NSApp?.modalWindow != nil && NSApp?.modalWindow !== window
        return pausePolicy.evaluate(
            onScreen: !window.isMiniaturized && window.occlusionState.contains(.visible),
            isKeyWindow: window.isKeyWindow,
            hasAttachedSheet: window.attachedSheet != nil || hasAppModal,
            focusInPane: focusInPane)
    }
    /// Whether the docked composer has a selection of its own (it then keeps Cmd+C).
    var composerHasSelection: (() -> Bool)?
    /// A file or image dropped on the transcript goes to the pane's composer, as if dropped
    /// there: true when it took it. Nil (a transcript with no composer) takes no drops.
    var onDropFiles: ((NSPasteboard) -> Bool)? {
        didSet {
            guard (onDropFiles == nil) != (oldValue == nil) else { return }
            if onDropFiles == nil {
                unregisterDraggedTypes()
            } else {
                registerForDraggedTypes([.fileURL, .png, .tiff])
            }
        }
    }

    private func dropOperation(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard onDropFiles != nil, PCodePastedImage.canPaste(sender.draggingPasteboard) else { return [] }
        return .copy
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropOperation(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDropFiles?(sender.draggingPasteboard) ?? false
    }
    /// Maps the app's typography before the rows use it (an inspector card draws smaller).
    private let typographyTransform: ((PCodeTypographySnapshot) -> PCodeTypographySnapshot)?
    /// Set when this transcript sits inside another scroll view (an inspector card): a
    /// gesture it can't scroll any further goes to the outer one instead of stopping here.
    var forwardsEdgeScrollToOuter = false
    private var scrollGestureGoesOuter = false
    private var scrollGestureDecided = false

    var isJumpToBottomVisible: Bool { !jumpToBottomButton.isHidden }

    /// Hide the pill while the pane's composer shows a toast (they share the same spot).
    func followComposerToast(_ toast: AnyPublisher<String?, Never>?) {
        composerToastCancellable = toast?
            .map { $0 != nil }
            .removeDuplicates()
            .sink { [weak self] showing in self?.isJumpToBottomSuppressed = showing }
        if toast == nil { isJumpToBottomSuppressed = false }
    }

    private weak var turnPane: PCodeSessionPane?
    private var turnSubscription: AnyCancellable?

    /// A parked transcript can be remounted in another presentation of the same pane.
    /// Bind only the native transcript; unrelated viewers use their ordinary jump pill.
    func followTurn(in pane: PCodeSessionPane?) {
        turnPane = pane
        turnSubscription = pane?.composer.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncTurnPhase() }
        syncTurnPhase()
        notifyLatestChanged()
    }

    private func syncTurnPhase() {
        let document = transcriptDocumentView
        // Managing MCP servers must not displace a finished result or its scroll range.
        if let session = turnPane?.composer, session.isTurnRunning, !session.state.isOnlyMCPWork {
            guard document.turnPhaseView == nil else { return }
            let host = NSHostingView(rootView: PCodeTurnPhaseView(session: session))
            host.appearance = NSAppearance(named: document.theme.isDark ? .darkAqua : .aqua)
            host.sizingOptions = []
            host.isHidden = !isContentVisible
            document.setTurnPhaseView(host)
        } else {
            guard document.turnPhaseView != nil else { return }
            document.setTurnPhaseView(nil)
        }
        applyJumpToBottomVisibility()
    }

    var showsLatest: Bool { isContentVisible && jumpToBottomWanted && transcriptDocumentView.turnPhaseView != nil }

    private func notifyLatestChanged() {
        guard let pane = turnPane, pane.transcriptScrollView === self else { return }
        pcodeTranscriptLatestChanged.send(ObjectIdentifier(pane))
    }

    private func applyJumpToBottomVisibility() {
        notifyLatestChanged()
        let visible = jumpToBottomWanted && transcriptDocumentView.turnPhaseView == nil && !isJumpToBottomSuppressed
        jumpToBottomButton.isHidden = !visible
        if visible { layoutJumpToBottomButton() }
        if jumpToBottomScrim.isActive != visible { jumpToBottomScrim.setActive(visible) }
    }

    /// What the plan drawer covers at the top. A transcript that fills the pane stays put, and
    /// can scroll its first lines clear of the drawer; a shorter one starts below it.
    var topContentInset: CGFloat {
        get { topContentInsetValue }
        set {
            let clamped = max(0, newValue)
            guard abs(clamped - topContentInsetValue) > 0.5 else { return }
            topContentInsetValue = clamped
            applyTopInset()
        }
    }

    var bottomContentInset: CGFloat {
        get { bottomContentInsetValue }
        set {
            let clamped = max(0, newValue)
            guard abs(clamped - bottomContentInsetValue) > 0.5 else { return }
            bottomContentInsetValue = clamped
            applyContentInsets()
        }
    }

    /// Additional bottom scrollback clearance for transient floating overlays (e.g. pending
    /// steering/queued bubbles). Unlike `bottomContentInset`, this only pads `contentInsets.bottom`
    /// so `Jump to bottom`, the dissolve fade, and the scrollbar stay anchored to the dock.
    var extraBottomScrollPadding: CGFloat {
        get { extraBottomScrollPaddingValue }
        set {
            let clamped = max(0, newValue)
            guard abs(clamped - extraBottomScrollPaddingValue) > 0.5 else { return }
            extraBottomScrollPaddingValue = clamped
            applyContentInsets()
        }
    }

    private func applyTopInset() {
        automaticallyAdjustsContentInsets = false
        transcriptDocumentView.withInsetAdjustmentSuppressed {
            let origin = contentView.bounds.origin
            contentInsets.top = topContentInsetValue
            // AppKit moves the content along with its top inset; keep the lines on screen where
            // they are, but leave no gap above the first one once the inset is gone.
            contentView.scroll(to: NSPoint(x: origin.x, y: max(-topContentInsetValue, origin.y)))
            reflectScrolledClipView(contentView)
        }
        needsLayout = true
        // Rows that fill the pane keep their bottom, and any glide to it, as they were.
        let filled = transcriptDocumentView.layoutEngine.totalHeight + contentInsets.bottom
        if transcriptDocumentView.following.followsBottom, filled < contentView.bounds.height {
            transcriptDocumentView.repinToBottomForInsetChange()
        } else {
            transcriptDocumentView.wakeRevealIfVisible()
        }
        transcriptDocumentView.refreshJumpToBottomVisibility()
    }

    private func applyContentInsets() {
        let totalBottom = bottomContentInsetValue + extraBottomScrollPaddingValue
        automaticallyAdjustsContentInsets = false
        transcriptDocumentView.withInsetAdjustmentSuppressed {
            contentInsets = NSEdgeInsets(top: topContentInsetValue, left: 0, bottom: totalBottom, right: 0)
            scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: bottomContentInsetValue, right: 0)
        }
        needsLayout = true
        if transcriptDocumentView.following.followsBottom {
            transcriptDocumentView.repinToBottomForInsetChange()
        } else {
            transcriptDocumentView.wakeRevealIfVisible()
        }
        transcriptDocumentView.refreshJumpToBottomVisibility()
    }

    init(
        typography: PCodeTypography = .shared,
        theme: PCodeTranscriptTheme,
        allowsNoteDemotion: Bool = true,
        typographyTransform: ((PCodeTypographySnapshot) -> PCodeTypographySnapshot)? = nil
    ) {
        self.typographyTransform = typographyTransform
        self.transcriptDocumentView = PCodeTranscriptDocumentView(
            typography: typographyTransform?(typography.snapshot) ?? typography.snapshot,
            theme: theme)
        if !allowsNoteDemotion {
            self.transcriptDocumentView.demoteNotes = false
            self.transcriptDocumentView.foldsFinishedWork = false
        }
        let revealPrefs = PCodeTranscriptPreferences.shared
        self.transcriptDocumentView.reveals.look = .init(
            effect: revealPrefs.revealEffect,
            params: .effective(for: revealPrefs.revealEffect, tuned: revealPrefs.revealParams),
            appliesToBlocks: revealPrefs.revealEffectOnBlocks)
        super.init(frame: .zero)

        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        drawsBackground = false
        borderType = .noBorder
        documentView = transcriptDocumentView
        contentView.postsBoundsChangedNotifications = true
        appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)

        findBarPosition = .aboveContent
        textFinder.client = transcriptDocumentView
        textFinder.findBarContainer = self
        textFinder.isIncrementalSearchingEnabled = true
        transcriptDocumentView.find.attach(textFinder)

        bottomDissolveView.applyTheme(theme)
        addSubview(bottomDissolveView)
        jumpToBottomScrim.applyTheme(theme)
        addSubview(jumpToBottomScrim)
        streamingThumb.isHidden = true
        addSubview(streamingThumb)

        jumpToBottomButton.title = "↓  Jump to bottom"
        jumpToBottomButton.isHidden = true
        jumpToBottomButton.target = self
        jumpToBottomButton.action = #selector(jumpToBottomPressed)
        transcriptDocumentView.turnPhaseView?.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        jumpToBottomButton.applyTheme(theme)
        addSubview(jumpToBottomButton)

        let returnLabel = "Return to previous position"
        returnToPreviousButton.isHidden = true
        returnToPreviousButton.imagePosition = .imageOnly
        returnToPreviousButton.image = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: returnLabel)
        returnToPreviousButton.toolTip = returnLabel
        returnToPreviousButton.setAccessibilityLabel(returnLabel)
        returnToPreviousButton.target = self
        returnToPreviousButton.action = #selector(returnToPreviousPressed)
        returnToPreviousButton.applyTheme(theme)
        addSubview(returnToPreviousButton)

        transcriptDocumentView.onReturnToPreviousVisibilityChanged = { [weak self] visible in
            self?.returnToPreviousButton.isHidden = !visible
        }
        transcriptDocumentView.onJumpToBottomVisibilityChanged = { [weak self] visible in
            guard let self else { return }
            self.jumpToBottomWanted = visible
            self.applyJumpToBottomVisibility()
        }
        transcriptDocumentView.onSmoothGlideActiveChanged = { [weak self] active in
            guard let self else { return }
            self.bottomDissolveView.setActive(active)
            // A hold, focus loss or manual scroll may stop a glide before its last tick.
            if !active { self.reflectScrolledClipView(self.contentView) }
        }

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            self?.transcriptDocumentView.handleWillStartLiveScroll()
        })
        observers.append(nc.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            self?.transcriptDocumentView.handleDidEndLiveScroll()
        })
        observers.append(nc.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: contentView,
            queue: .main
        ) { [weak self] _ in
            self?.transcriptDocumentView.handleBoundsDidChange()
        })

        subscribeTypography(typography)
        autoExpandCancellable = PCodeTranscriptPreferences.shared.$autoExpand
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] categories in
                self?.transcriptDocumentView.autoExpand = categories
            }
        preferencesCancellable = PCodeTranscriptPreferences.shared.$groupTools
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] grouped in
                self?.transcriptDocumentView.groupTools = grouped
            }
        if allowsNoteDemotion {
            demoteNotesCancellable = PCodeTranscriptPreferences.shared.$demoteNotes
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] demote in
                    self?.transcriptDocumentView.demoteNotes = demote
                }
            foldFinishedWorkCancellable = PCodeTranscriptPreferences.shared.$foldFinishedWork
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] fold in
                    self?.transcriptDocumentView.foldsFinishedWork = fold
                }
            foldSectionsCancellable = PCodeTranscriptPreferences.shared.$foldSections
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] fold in
                    self?.transcriptDocumentView.foldsSections = fold
                }
        }
        promptStyleCancellable = PCodeTranscriptPreferences.shared.$promptStyle
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] style in
                self?.transcriptDocumentView.promptStyle = style
            }
        let prefs = PCodeTranscriptPreferences.shared
        // `@Published` emits before the stored value changes, so use the emitted values.
        revealEffectCancellable = prefs.$revealBlurRise
            .combineLatest(prefs.$revealEdgeTint, prefs.$revealEffectOnBlocks, prefs.$revealParams)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] blur, tint, onBlocks, params in
                guard let self, self.followsRevealEffectPreference else { return }
                let effect = PCodeRevealEffect.from(blurRise: blur, edgeTint: tint)
                let doc = self.transcriptDocumentView
                doc.reveals.look = .init(
                    effect: effect, params: .effective(for: effect, tuned: params), appliesToBlocks: onBlocks)
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        firstResponderObservation?.invalidate()
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window {
            teardownWindowObservers()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        teardownWindowObservers()
        if let window {
            let nc = NotificationCenter.default
            let names: [Notification.Name] = [
                NSWindow.didBecomeKeyNotification,
                NSWindow.didResignKeyNotification,
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
            ]
            for name in names {
                windowObservers.append(nc.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    self?.refreshPaneActiveState()
                })
            }
            // Hover tracking is key-window only, so no mouseExited follows the window
            // losing key: drop a peek and the row hover then.
            windowObservers.append(nc.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.transcriptDocumentView.rowPeek.cancel()
                self?.transcriptDocumentView.clearRowHover()
            })
            windowObservers.append(nc.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.teardownWindowObservers()
                self?.refreshPaneActiveState()
            })
            // `attachedSheet` is only set once the sheet is up, so look again on the next turn.
            for name in [NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification] {
                windowObservers.append(nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    self?.scheduleRefreshPaneActiveState()
                })
            }
            firstResponderObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
                self?.scheduleRefreshPaneActiveState()
            }
        }
        refreshPaneActiveState()
    }

    override func viewDidHide() {
        super.viewDidHide()
        refreshPaneActiveState()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        refreshPaneActiveState()
    }

    func refreshPaneActiveState() {
        pendingPaneActiveRefresh = false
        let activity: PCodePaneActivity
        if !isContentVisible {
            activity = PCodePaneActivity(isActive: false, isOnScreen: false, isCovered: false)
        } else if let provider = paneActivityProvider {
            activity = provider()
        } else if let provider = isPaneActiveProvider {
            let active = provider()
            activity = PCodePaneActivity(isActive: active, isOnScreen: active, isCovered: false)
        } else {
            return
        }
        let previous = lastPaneActivity
        lastPaneActivity = activity
        let lostVisibility = (previous?.isOnScreen ?? true) && !activity.isOnScreen
        let becameCovered = !(previous?.isCovered ?? false) && activity.isCovered
        transcriptDocumentView.setPaneOnScreen(activity.isOnScreen)
        transcriptDocumentView.setPaneActive(
            activity.isActive,
            forcePause: lostVisibility || becameCovered)
        // Resuming may snap to the bottom after the catch-up measurement. Report the
        // final viewport, not the one between mounting and that scroll.
        if previous?.isOnScreen == false && activity.isOnScreen {
            transcriptDocumentView.updateVisibleTurnIfNeeded()
        }
    }

    private func scheduleRefreshPaneActiveState() {
        guard !pendingPaneActiveRefresh else { return }
        pendingPaneActiveRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingPaneActiveRefresh else { return }
            self.refreshPaneActiveState()
        }
    }

    private func teardownWindowObservers() {
        firstResponderObservation?.invalidate()
        firstResponderObservation = nil
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        windowObservers.removeAll()
    }

    private var zoomTypography: PCodeTypography?
    private var pinch = PCodeTranscriptPinch()

    override func magnify(with event: NSEvent) {
        guard let typography = zoomTypography else { return super.magnify(with: event) }
        let size = pinch.update(size: typography.size, delta: Double(event.magnification), phase: event.phase)
        if size != typography.size { typography.size = size }
    }

    override func smartMagnify(with event: NSEvent) {
        let doc = transcriptDocumentView
        let point = doc.convert(event.locationInWindow, from: nil)
        guard let block = doc.magnifiedBlock(at: point) else { return super.smartMagnify(with: event) }
        PCodeWorkspacePreview.show(block, background: doc.theme.codeBackground, from: self)
    }

    func subscribeTypography(_ typography: PCodeTypography) {
        zoomTypography = typography
        typographyCancellable = typography.snapshotPublisher.sink { [weak self] snapshot in
            guard let self else { return }
            self.transcriptDocumentView.updateAppearance(
                typography: self.typographyTransform?(snapshot) ?? snapshot,
                theme: self.transcriptDocumentView.theme)
        }
    }

    func applyTheme(_ theme: PCodeTranscriptTheme) {
        transcriptDocumentView.turnPhaseView?.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        jumpToBottomButton.applyTheme(theme)
        returnToPreviousButton.applyTheme(theme)
        bottomDissolveView.applyTheme(theme)
        jumpToBottomScrim.applyTheme(theme)
    }

    @objc private func returnToPreviousPressed() {
        transcriptDocumentView.returnToPreviousPosition()
    }

    @objc func jumpToBottomPressed() {
        transcriptDocumentView.scrollToBottomAndPin(byReader: true)
        transcriptDocumentView.onUserScrolledToEnd?()
    }

    override func scrollWheel(with event: NSEvent) {
        guard forwardsEdgeScrollToOuter else {
            super.scrollWheel(with: event)
            return
        }
        // Decide once per gesture (and keep it through momentum) so a flick that reaches
        // the end doesn't hand over to the outer scroll view halfway through.
        let startsGesture = event.phase == .began || event.phase == .mayBegin
            || (event.phase == [] && event.momentumPhase == [])
        if startsGesture {
            scrollGestureDecided = false
            scrollGestureGoesOuter = false
        }
        // On the first event that moves: a `.began` can carry no vertical delta yet.
        if !scrollGestureDecided, abs(event.scrollingDeltaY) > 0.01 {
            scrollGestureDecided = true
            scrollGestureGoesOuter = !canScrollInner(deltaY: event.scrollingDeltaY)
        }
        if scrollGestureGoesOuter, let outer = superview?.enclosingScrollView {
            outer.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    /// Nothing left below the viewport (also true when everything fits).
    var isScrolledToBottom: Bool { !canScrollInner(deltaY: -1) }

    /// Whether a vertical scroll by `deltaY` (positive scrolls toward the top) moves this view.
    private func canScrollInner(deltaY: CGFloat) -> Bool {
        let clip = contentView.bounds
        let docHeight = transcriptDocumentView.frame.height
        let top = -contentInsets.top
        let bottom = docHeight - clip.height + contentInsets.bottom
        guard bottom > top + 1 else { return false }
        if abs(deltaY) < 0.01 { return true }
        return deltaY > 0 ? clip.origin.y > top + 0.5 : clip.origin.y < bottom - 0.5
    }

    /// Whether Cmd+C should copy the transcript's selection although the keyboard is
    /// elsewhere (the composer): typing after selecting moves the keyboard there and
    /// leaves the highlight, which must stay copyable. The composer's own selection wins.
    func copiesSelectionForComposer(firstResponder: NSResponder?) -> Bool {
        guard transcriptDocumentView.textSelection.hasSelectedText else { return false }
        if let view = firstResponder as? NSView, view === self || view.isDescendant(of: self) {
            // The document view copies from its own `keyDown`.
            return false
        }
        return !(composerHasSelection?() ?? false)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor, let window, window.isKeyWindow else {
            return super.performKeyEquivalent(with: event)
        }
        let allowed: Bool
        if let predicate = canHandleFindShortcut {
            allowed = predicate()
        } else if let responder = window.firstResponder as? NSView {
            allowed = (responder === self || responder.isDescendant(of: self))
        } else {
            allowed = false
        }
        guard allowed else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased() {
            if chars == "c", copiesSelectionForComposer(firstResponder: window.firstResponder) {
                transcriptDocumentView.copy(nil)
                return true
            }
            if chars == "f", textFinder.validateAction(.showFindInterface) {
                textFinder.performAction(.showFindInterface)
                return true
            }
            if chars == "g", isFindBarVisible, textFinder.validateAction(.nextMatch) {
                textFinder.performAction(.nextMatch)
                return true
            }
        } else if flags == [.command, .shift],
                  let chars = event.charactersIgnoringModifiers?.lowercased(),
                  chars == "g",
                  isFindBarVisible,
                  textFinder.validateAction(.previousMatch)
        {
            textFinder.performAction(.previousMatch)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func layoutVirtualizedContent() {
        let clipWidth = contentView.bounds.width
        let clipHeight = contentView.bounds.height
        if clipWidth > 0, abs(transcriptDocumentView.frame.width - clipWidth) > 0.5 {
            transcriptDocumentView.frame.size.width = clipWidth
        }
        let topEdge = topEdgeInWindow()
        if clipHeight > 0, abs(clipHeight - lastClipHeight) > 0.5 {
            let heightDelta = lastClipHeight > 0 ? clipHeight - lastClipHeight : nil
            lastClipHeight = clipHeight
            if transcriptDocumentView.following.followsBottom {
                transcriptDocumentView.repinToBottomForInsetChange()
            } else {
                // Chrome above the transcript came or went (the active agents strip, the
                // attention banner): the top edge moved and the bottom did not. A reader
                // scrolled up keeps the text where it is on screen instead of riding the edge.
                if let heightDelta, let topEdge, let lastTopEdge = lastTopEdgeInWindow {
                    let topDelta = topEdge - lastTopEdge
                    if abs(topDelta) > 0.5, abs(heightDelta + topDelta) <= 0.5 {
                        transcriptDocumentView.shiftScrollOrigin(by: topDelta)
                    }
                }
                transcriptDocumentView.wakeRevealIfVisible()
            }
            transcriptDocumentView.refreshJumpToBottomVisibility()
        }
        lastTopEdgeInWindow = topEdge
        transcriptDocumentView.resolvePendingAnswerReveal()
        let dissolveH: CGFloat = 28
        let bottomOffset = bottomContentInsetValue
        let dissolveY: CGFloat = isFlipped ? (bounds.height - bottomOffset - dissolveH) : bottomOffset
        bottomDissolveView.frame = CGRect(x: 0, y: dissolveY, width: bounds.width, height: dissolveH)
        layoutJumpToBottomButton()

        let viewport = contentView.frame
        let side: CGFloat = 28
        let x = userInterfaceLayoutDirection == .rightToLeft ? viewport.minX + 20 : viewport.maxX - side - 20
        let top = topContentInsetValue + 12
        let y = isFlipped ? viewport.minY + top : viewport.maxY - side - top
        returnToPreviousButton.frame = CGRect(x: x, y: y, width: side, height: side)
    }

    private func layoutJumpToBottomButton() {
        let naturalWidth = ceil(jumpToBottomButton.fittingSize.width)
        let width = max(136, naturalWidth + 24)
        let height = Self.jumpToBottomHeight
        let gap = Self.jumpToBottomGap
        let x = floor((bounds.width - width) * 0.5)
        let bottomOffset = bottomContentInsetValue
        let y: CGFloat = isFlipped ? (bounds.height - bottomOffset - height - gap) : (bottomOffset + gap)
        jumpToBottomButton.frame = CGRect(x: x, y: y, width: width, height: height)
        let scrimHeight = Self.jumpToBottomScrimHeight
        let scrimY: CGFloat = isFlipped ? (bounds.height - bottomOffset - scrimHeight) : bottomOffset
        jumpToBottomScrim.frame = CGRect(x: 0, y: scrimY, width: bounds.width, height: scrimHeight)
    }
}

/// SwiftUI bridge hosting `PCodeTranscriptScrollView` with explicit `NSAppearance` forwarding
/// and optional live streaming replay (`1×` or `4×`).
struct PCodeTranscriptRepresentable: NSViewRepresentable {
    let sessionID: String
    let turns: [PCodePeekTurn]
    let theme: PCodeTranscriptTheme
    let typography: PCodeTypography
    let pinToBottom: Bool
    let replayActive: Bool
    let replaySpeed: Double
    let onReplayFinished: (() -> Void)?
    /// Offers "Fork into New Session…" on each turn (turn ID, turn number, prompt excerpt).
    let onForkSessionFromTurn: ((String, Int?, String) -> Void)?

    init(
        sessionID: String,
        turns: [PCodePeekTurn],
        theme: PCodeTranscriptTheme,
        typography: PCodeTypography = .shared,
        pinToBottom: Bool = false,
        replayActive: Bool = false,
        replaySpeed: Double = 1.0,
        onReplayFinished: (() -> Void)? = nil,
        onForkSessionFromTurn: ((String, Int?, String) -> Void)? = nil
    ) {
        self.onForkSessionFromTurn = onForkSessionFromTurn
        self.sessionID = sessionID
        self.turns = turns
        self.theme = theme
        self.typography = typography
        self.pinToBottom = pinToBottom
        self.replayActive = replayActive
        self.replaySpeed = replaySpeed
        self.onReplayFinished = onReplayFinished
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> PCodeTranscriptScrollView {
        let scrollView = PCodeTranscriptScrollView(typography: typography, theme: theme)
        scrollView.transcriptDocumentView.menus.onForkSessionFromTurn = onForkSessionFromTurn
        let initialThinking = PCodeThinkingVisibility.initialVisibility(
            sessionID: sessionID.isEmpty ? nil : sessionID,
            hostID: nil)
        scrollView.transcriptDocumentView.setShowThinking(initialThinking, animate: false)
        context.coordinator.lastSessionID = sessionID
        context.coordinator.lastTurnCount = turns.count
        context.coordinator.lastTurnBlockCount = turns.last?.blocks.count ?? 0
        context.coordinator.lastTheme = theme
        context.coordinator.lastTypographySnapshot = typography.snapshot
        context.coordinator.lastTypographyObjectID = ObjectIdentifier(typography)
        context.coordinator.lastReplayActive = replayActive
        context.coordinator.lastReplaySpeed = replaySpeed
        if replayActive {
            context.coordinator.startReplay(
                turns: turns,
                speedMultiplier: replaySpeed,
                documentView: scrollView.transcriptDocumentView,
                onComplete: onReplayFinished)
        } else {
            let items = PCodeTranscriptItem.flatten(turns: turns)
            scrollView.transcriptDocumentView.setItems(items, pinToBottom: pinToBottom)
        }
        return scrollView
    }

    func updateNSView(_ nsView: PCodeTranscriptScrollView, context: Context) {
        let coord = context.coordinator
        let snap = typography.snapshot
        let typoID = ObjectIdentifier(typography)
        nsView.transcriptDocumentView.menus.onForkSessionFromTurn = onForkSessionFromTurn

        if coord.lastTypographyObjectID != typoID {
            coord.lastTypographyObjectID = typoID
            nsView.subscribeTypography(typography)
        }

        if coord.lastTheme != theme || coord.lastTypographySnapshot != snap {
            coord.lastTheme = theme
            coord.lastTypographySnapshot = snap
            nsView.transcriptDocumentView.updateAppearance(
                typography: snap,
                theme: theme)
            nsView.applyTheme(theme)
        }

        let lastBlocks = turns.last?.blocks.count ?? 0
        let sessionChanged = coord.lastSessionID != sessionID
        let contentChanged = (sessionChanged
            || coord.lastTurnCount != turns.count
            || coord.lastTurnBlockCount != lastBlocks)
        let replayChanged = (coord.lastReplayActive != replayActive)
        let speedChanged = abs(coord.lastReplaySpeed - replaySpeed) > 0.01

        if contentChanged || replayChanged || (replayActive && speedChanged) {
            if sessionChanged {
                // Clear the previous session's rows first so changing `showThinking`
                // does not re-project rows that are about to be replaced.
                nsView.transcriptDocumentView.setItems([], pinToBottom: pinToBottom)
                let initialThinking = PCodeThinkingVisibility.initialVisibility(
                    sessionID: sessionID.isEmpty ? nil : sessionID,
                    hostID: nil)
                nsView.transcriptDocumentView.setShowThinking(initialThinking, animate: false)
            }
            coord.lastSessionID = sessionID
            coord.lastTurnCount = turns.count
            coord.lastTurnBlockCount = lastBlocks
            coord.lastReplayActive = replayActive
            coord.lastReplaySpeed = replaySpeed

            if replayActive {
                coord.replayCompletedNaturally = false
                coord.startReplay(
                    turns: turns,
                    speedMultiplier: replaySpeed,
                    documentView: nsView.transcriptDocumentView,
                    onComplete: onReplayFinished)
            } else {
                coord.stopReplay()
                if contentChanged || !coord.replayCompletedNaturally {
                    coord.replayCompletedNaturally = false
                    let items = PCodeTranscriptItem.flatten(turns: turns)
                    nsView.transcriptDocumentView.setItems(items, pinToBottom: pinToBottom)
                } else {
                    coord.replayCompletedNaturally = false
                }
            }
        }
    }

    static func dismantleNSView(_ nsView: PCodeTranscriptScrollView, coordinator: Coordinator) {
        coordinator.stopReplay()
    }

    final class Coordinator {
        var lastSessionID: String = ""
        var lastTurnCount: Int = 0
        var lastTurnBlockCount: Int = 0
        var lastTheme: PCodeTranscriptTheme?
        var lastTypographySnapshot: PCodeTypographySnapshot?
        var lastTypographyObjectID: ObjectIdentifier?
        var lastReplayActive: Bool = false
        var lastReplaySpeed: Double = 1.0
        var replayCompletedNaturally: Bool = false
        private var replayer: PCodeTranscriptStreamReplayer?

        func startReplay(
            turns: [PCodePeekTurn],
            speedMultiplier: Double,
            documentView: PCodeTranscriptDocumentView,
            onComplete: (() -> Void)?
        ) {
            stopReplay()
            replayCompletedNaturally = false
            let r = PCodeTranscriptStreamReplayer(
                turns: turns,
                documentView: documentView,
                speedMultiplier: speedMultiplier,
                onComplete: { [weak self] in
                    self?.replayer = nil
                    self?.replayCompletedNaturally = true
                    onComplete?()
                })
            replayer = r
            r.start()
        }

        func stopReplay() {
            replayer?.stop()
            replayer = nil
        }
    }
}
