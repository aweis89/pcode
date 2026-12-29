import AppKit
import AVFoundation
import Combine
import QuartzCore
import QuickLookUI
import SwiftUI

/// Jump to bottom in the row above the editor, outside the scrollback so it covers no text.
/// A running turn adds a spinner: there the button also resumes following.
struct TranscriptLatestButton: View {
    let pane: SessionPane
    let isLive: Bool
    @Environment(\.pcodeStripDensity) private var density

    var body: some View {
        Button {
            pane.transcriptScrollView?.jumpToBottomPressed()
        } label: {
            HStack(spacing: 5) {
                if isLive {
                    MinimalArcSpinner(primary: .pcodeRunning, secondary: .pcodeRunningTrail)
                        .frame(width: 12, height: 12)
                }
                if density.showsLabels { Text("Latest").lineLimit(1) }
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
            }
            .fontWeight(.semibold)
            .fixedSize()
            .padding(.horizontal, density.showsLabels ? 7 : 3)
            .frame(minHeight: 20)
            .background(Color.accentColor.opacity(0.19), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(isLive ? "Follow the live transcript" : "Jump to bottom")
        .accessibilityLabel("Latest")
    }
}

/// The pane's scroll view is weak and can change without remounting the strip. Read the
/// current one after the SwiftUI update, never a previous mount's queued visibility.
private let pcodeTranscriptLatestChanged = PassthroughSubject<ObjectIdentifier, Never>()

/// Whether `pane`'s transcript has scrolled away from its end. While mounted, the row it
/// builds is where the transcript's jump control shows, unless `rowHidden`.
struct TranscriptLatestReader<Content: View>: View {
    let pane: SessionPane
    var rowHidden = false
    @ViewBuilder let content: (Bool) -> Content
    @State private var visible = false

    private func refresh() {
        visible = pane.transcriptScrollView?.showsLatest == true
    }

    var body: some View {
        content(visible)
            .onAppear(perform: refresh)
            .onChange(of: pane.id) { _, _ in refresh() }
            .background {
                if !rowHidden {
                    Color.clear
                        .onAppear {
                            pane.jumpControlRows += 1
                            refresh()
                        }
                        .onDisappear { pane.jumpControlRows -= 1 }
                        .id(pane.id)
                }
            }
            // Hop after receiving: a publisher that hops is made anew by each redraw, which
            // drops a change on its way and leaves the control showing.
            .onReceive(pcodeTranscriptLatestChanged) { changed in
                guard changed == ObjectIdentifier(pane) else { return }
                DispatchQueue.main.async { refresh() }
            }
    }
}

/// Shared chrome for the floating transcript navigation controls: a round arrow at the
/// transcript's trailing edge.
final class TranscriptNavigationButton: NSButton {
    static let side: CGFloat = 28

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .inline
        imagePosition = .imageOnly
        wantsLayer = true
        layer?.cornerRadius = Self.side / 2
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

    func configure(symbol: String, label: String) {
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        toolTip = label
        setAccessibilityLabel(label)
    }

    func applyTheme(_ theme: TranscriptTheme) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = theme.floatingFill.cgColor
            layer?.borderColor = theme.floatingBorder.cgColor
            layer?.shadowColor = NSColor.black.cgColor
        }
        contentTintColor = theme.foreground
    }
}

/// Non-interactive soft bottom-edge dissolve overlay shown while the smooth-scroll conveyor glides.
final class BottomDissolveView: NSView {
    private let gradientLayer = CAGradientLayer()
    private(set) var isActive = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        gradientLayer.opacity = 0
        layer?.addSublayer(gradientLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyTheme(_ theme: TranscriptTheme) {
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
        Motion.runLayerTransaction(
            animated: true,
            duration: active ? Motion.microDuration : 0.24,
            timing: Motion.easeOut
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
final class StreamingThumb: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private var accent = NSColor.pcodeAccent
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
struct TranscriptPinch {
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
        return Typography.clampSize(start * (1 + magnification))
    }
}

/// A temporary reader above the workspace. Never resize or reparent virtualized rows:
/// dismissing the reader leaves the original scroll position and disclosure state intact.
final class WorkspacePreview: NSView {
    private weak var previousResponder: NSResponder?
    private var closeContent: () -> Void = {}

    static func active(in window: NSWindow?) -> WorkspacePreview? {
        window?.contentView?.superview?.subviews.last { $0 is WorkspacePreview } as? WorkspacePreview
    }

    static func dismissActive(in window: NSWindow?) -> Bool {
        guard let overlay = active(in: window) else { return false }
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
        guard let file = localFile(url), source.window != nil else { return false }
        // Quick Look plays videos in another process, which can keep Escape to itself.
        if MarkdownImage.Kind(file) != .other { return showMedia([file], at: 0, from: source) }
        guard let view = QLPreviewView(frame: .zero, style: .normal) else { return false }
        view.previewItem = file as NSURL
        present(view, from: source, focus: view) { [weak view] in view?.close() }
        return true
    }

    /// The large view of one of an answer's files, over the dimmed conversation.
    static func showMedia(
        _ files: [URL], at index: Int, player: MediaPlayer? = nil, ask: ((ComposerQuote) -> Void)? = nil,
        source showSource: ((URL) -> Void)? = nil, from source: NSView
    ) -> Bool {
        guard let root = source.window?.contentView?.superview, files.indices.contains(index),
              localFile(files[index]) != nil else { return false }
        show(MediaViewer(files: files, index: index, player: player, ask: ask, showSource: showSource), in: root)
        return true
    }

    private static func show(_ viewer: MediaViewer, in root: NSView) {
        _ = dismissActive(in: root.window)
        let overlay = WorkspacePreview(frame: .zero)
        viewer.onDismiss = { [weak overlay] in overlay?.dismiss() }
        overlay.closeContent = { [weak viewer] in viewer?.close() }
        viewer.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(viewer)
        NSLayoutConstraint.activate([
            viewer.topAnchor.constraint(equalTo: overlay.topAnchor),
            viewer.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            viewer.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            viewer.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
        ])
        overlay.place(in: root, background: .black.withAlphaComponent(0.92), focus: viewer.focusTarget)
    }

    /// A chart large, on the transcript's own background.
    static func showChart(_ spec: ChartSpec, theme: TranscriptTheme, from source: NSView) {
        let chart = NSHostingView(rootView: ChartFigure(spec: spec, theme: theme, isLarge: true)
            .padding(.horizontal, 48).padding(.vertical, 32)
            .frame(maxWidth: 1200, maxHeight: 760)
            .frame(maxWidth: .infinity, maxHeight: .infinity))
        chart.sizingOptions = []
        present(chart, from: source, focus: chart, background: theme.background)
    }

    /// Two or more pictures large, zoomed and panned as one.
    static func showComparison(
        _ spec: ComparisonSpec, sizes: [CGSize?], layout: ComparisonLayout, initialIndex: Int = 0,
        choose: @escaping (ComparisonLayout) -> Void, ask: ((ComposerQuote) -> Void)?, from source: NSView
    ) -> Bool {
        guard let root = source.window?.contentView?.superview else { return false }
        let stage = ComparisonStage(spec, sizes: sizes, layout: layout, initialIndex: initialIndex, choose: choose)
        show(MediaViewer(comparison: stage, ask: ask), in: root)
        return true
    }

    /// A session's collected assets in the large slideshow viewer, with filmstrip and reveal.
    static func showAssets(
        _ assets: [SessionAsset], at index: Int = 0, ask: ((ComposerQuote) -> Void)? = nil,
        reveal: ((String) -> Void)? = nil, from source: NSView
    ) -> Bool {
        guard let root = source.window?.contentView?.superview, !assets.isEmpty else { return false }
        let clamped = min(max(0, index), assets.count - 1)
        let viewer = MediaViewer(
            files: assets.map(\.file),
            index: clamped,
            player: nil,
            ask: ask,
            titles: assets.map(\.title),
            rowIDs: assets.map(\.rowID),
            onReveal: reveal)
        show(viewer, in: root)
        return true
    }

    /// Two clips large. `player` is the one already playing them in the answer, if any.
    static func showClips(
        _ spec: ComparisonSpec, sizes: [CGSize?], player: MediaPlayer?, ask: ((ComposerQuote) -> Void)?,
        from source: NSView
    ) {
        guard let root = source.window?.contentView?.superview,
              let shown = player ?? MediaPlayer(comparing: spec.files) else { return }
        show(MediaViewer(clips: spec, sizes: sizes, player: shown, ask: ask), in: root)
        if player == nil { shown.play() }
    }

    /// Top clearance below window title bar chrome so preview controls never crowd titlebar icons.
    static let topControlClearance: CGFloat = 14

    private static func present(
        _ content: NSView, from source: NSView, focus: NSView, background: NSColor = .windowBackgroundColor,
        onClose: @escaping () -> Void = {}
    ) {
        guard let root = source.window?.contentView?.superview else { return }
        let overlay = WorkspacePreview(frame: .zero)
        overlay.closeContent = onClose
        let close = NSButton(title: "Done", target: overlay, action: #selector(dismiss))
        close.keyEquivalent = "\u{1b}"
        for child in [content, close] {
            child.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(child)
        }
        let topClearance = overlay.topClearance(for: source.window, in: root)
        NSLayoutConstraint.activate([
            close.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -12),
            close.topAnchor.constraint(equalTo: overlay.topAnchor, constant: topClearance),
            content.topAnchor.constraint(equalTo: close.bottomAnchor, constant: 10),
            content.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
        ])
        overlay.place(in: root, background: background, focus: focus)
    }

    private func topClearance(for window: NSWindow?, in root: NSView) -> CGFloat {
        guard let window else { return Self.topControlClearance }
        let layoutRect = root.convert(window.contentLayoutRect, from: nil)
        let titlebarOverlap = max(0, root.bounds.maxY - layoutRect.maxY)
        let safeTop = max(safeAreaInsets.top, window.contentView?.safeAreaInsets.top ?? 0)
        let extra = max(0, safeTop - titlebarOverlap)
        return Self.topControlClearance + extra
    }

    /// Cover `root`, the window's frame view. Above the content view, never inside it:
    /// SwiftUI's hosting view leaves the layer of a subview it didn't make out of its tree, so
    /// the reader took every click unseen.
    private func place(in root: NSView, background: NSColor, focus: NSView) {
        guard let window = root.window else { return }
        frame = root.convert(window.contentLayoutRect, from: nil)
        previousResponder = window.firstResponder
        autoresizingMask = [.width, .height]
        wantsLayer = true
        layer?.backgroundColor = background.cgColor
        root.addSubview(self, positioned: .above, relativeTo: window.contentView)
        window.makeFirstResponder(focus)
    }

    override func smartMagnify(with event: NSEvent) { dismiss() }
    override func cancelOperation(_ sender: Any?) { dismiss() }

    @objc private func dismiss() {
        let host = window
        closeContent()
        removeFromSuperview()
        host?.makeFirstResponder(previousResponder)
    }
}

/// Native `NSScrollView` hosting `TranscriptDocumentView` with live-scroll observation
/// (without overriding `scrollWheel`, preserving AppKit responsive scrolling), a soft bottom-edge
/// dissolve during conveyor glides, and a "Jump to bottom" arrow when scrolled
/// up with no row above the editor to hold that control.
final class TranscriptScrollView: VirtualizedScrollView {
    let transcriptDocumentView: TranscriptDocumentView
    let textFinder = NSTextFinder()
    let jumpToBottomButton = TranscriptNavigationButton()
    let returnToPreviousButton = TranscriptNavigationButton()
    private let bottomDissolveView = BottomDissolveView()
    /// The document view wants a jump control (scrolled away from the end).
    private var jumpToBottomWanted = false
    private var composerToastCancellable: AnyCancellable?
    /// The row above the editor holds the jump control, so nothing floats over the text.
    var jumpControlInRow = false {
        didSet {
            guard jumpControlInRow != oldValue else { return }
            applyJumpToBottomVisibility()
        }
    }
    /// A composer toast is showing over the bottom edge: the arrow steps aside until it goes.
    var isJumpToBottomSuppressed = false {
        didSet {
            guard isJumpToBottomSuppressed != oldValue else { return }
            applyJumpToBottomVisibility()
        }
    }
    let streamingThumb = StreamingThumb(frame: .zero)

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
                let wasVisible = super.isFindBarVisible
                let focusWasInFindBar: Bool = {
                    guard wasVisible, !newValue, let window else { return false }
                    if let bar = findBarView, let view = window.firstResponder as? NSView,
                       view === bar || view.isDescendant(of: bar) {
                        return true
                    }
                    return window.firstResponder === window
                }()
                if newValue, !wasVisible { transcriptDocumentView.onWillJump?() }
                super.isFindBarVisible = newValue
                tile()
                transcriptDocumentView.isFinding = newValue
                if focusWasInFindBar, let window,
                   window.firstResponder === window || window.firstResponder == nil {
                    window.makeFirstResponder(transcriptDocumentView)
                }
                onFindBarChange?(newValue)
            }
        }
    }

    /// Seamless backing strip filling the trailing end of the native AppKit find bar behind
    /// `findScopeControl` so no background seam shows in Dark or Light mode.
    private final class FindScopeBackdropView: NSVisualEffectView {
        private let separatorLayer = CALayer()
        private let fallbackFillLayer = CALayer()
        private var usesVisualEffect = true

        override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            material = .headerView
            blendingMode = .withinWindow
            state = .followsWindowActiveState
            wantsLayer = true
            fallbackFillLayer.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "backgroundColor": NSNull()]
            separatorLayer.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "backgroundColor": NSNull()]
            layer?.addSublayer(fallbackFillLayer)
            layer?.addSublayer(separatorLayer)
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func match(findBar: NSView) {
            if let effect = Self.visualEffect(in: findBar) {
                material = effect.material
                blendingMode = effect.blendingMode
                state = effect.state
                usesVisualEffect = true
            } else {
                material = .headerView
                blendingMode = .withinWindow
                state = .followsWindowActiveState
                usesVisualEffect = false
            }
            updateColors()
        }

        private static func visualEffect(in view: NSView) -> NSVisualEffectView? {
            if let effect = view as? NSVisualEffectView { return effect }
            for subview in view.subviews {
                if let found = visualEffect(in: subview) { return found }
            }
            return nil
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateColors()
        }

        override func layout() {
            super.layout()
            let scale = window?.backingScaleFactor ?? 2
            let hairline = 1 / max(1, scale)
            fallbackFillLayer.frame = bounds
            separatorLayer.frame = CGRect(x: 0, y: max(0, bounds.height - hairline), width: bounds.width, height: hairline)
        }

        func updateColors() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                fallbackFillLayer.backgroundColor = usesVisualEffect
                    ? NSColor.clear.cgColor
                    : NSColor.windowBackgroundColor.cgColor
                separatorLayer.backgroundColor = NSColor.separatorColor.cgColor
            }
        }
    }

    private let findScopeBackdrop = FindScopeBackdropView(frame: .zero)
    /// Exposed for layout verification tests.
    var findScopeBackdropView: NSView { findScopeBackdrop }

    /// What Find looks through, at the end of the finder's own bar.
    private(set) lazy var findScopeControl = FindScopeControl(scope: transcriptDocumentView.findScope) {
        [weak self] scope in
        FindScope.saved = scope
        self?.transcriptDocumentView.findScope = scope
    }

    /// Re-run an active Find query immediately after `findScope` switches (`Conversation` ↔ `Everything`).
    func refreshFindForScopeChange() {
        findScopeControl.selectedSegment = FindScope.allCases.firstIndex(of: transcriptDocumentView.findScope) ?? 0
        guard isFindBarVisible else { return }
        let query = activeFindQuery()
        textFinder.cancelFindIndicator()
        textFinder.noteClientStringWillChange()
        guard !query.isEmpty else { return }

        let doc = transcriptDocumentView
        if let sel = doc.textSelection.selection, !sel.isEmpty {
            if doc.items.indices.contains(sel.lower.itemIndex),
               doc.findScope.covers(doc.items[sel.lower.itemIndex])
            {
                // Collapse to the start of the current match so `.nextMatch` re-selects it
                // in place instead of jumping forward past it.
                doc.textSelection.select(TranscriptSelection(anchor: sel.lower, focus: sel.lower))
            } else {
                doc.textSelection.select(nil)
            }
        }

        if textFinder.isIncrementalSearchingEnabled {
            textFinder.isIncrementalSearchingEnabled = false
            textFinder.isIncrementalSearchingEnabled = true
        }

        if let searchField = findBarSearchField(), searchField.stringValue.isEmpty {
            searchField.stringValue = query
        }
        let findPasteboard = NSPasteboard(name: .find)
        if findPasteboard.string(forType: .string) != query {
            findPasteboard.clearContents()
            findPasteboard.setString(query, forType: .string)
        }

        if hasInScopeMatch(for: query), textFinder.validateAction(.nextMatch) {
            textFinder.performAction(.nextMatch)
        }
    }

    func syncFindBarSearchStringIfVisible(_ query: String) {
        guard isFindBarVisible, !query.isEmpty else { return }
        if let searchField = findBarSearchField() {
            searchField.stringValue = query
        }
        textFinder.cancelFindIndicator()
        textFinder.noteClientStringWillChange()
        if textFinder.isIncrementalSearchingEnabled {
            textFinder.isIncrementalSearchingEnabled = false
            textFinder.isIncrementalSearchingEnabled = true
        }
    }

    private func findBarSearchField() -> NSSearchField? {
        guard let bar = findBarView else { return nil }
        return Self.firstSearchField(in: bar)
    }

    private static func firstSearchField(in view: NSView) -> NSSearchField? {
        if let field = view as? NSSearchField { return field }
        for subview in view.subviews {
            if let found = firstSearchField(in: subview) { return found }
        }
        return nil
    }

    private func activeFindQuery() -> String {
        if let field = findBarSearchField() {
            return field.stringValue
        }
        return NSPasteboard(name: .find).string(forType: .string) ?? ""
    }

    private func hasInScopeMatch(for query: String) -> Bool {
        guard !query.isEmpty else { return false }
        let doc = transcriptDocumentView
        for idx in doc.items.indices where doc.findScope.covers(doc.items[idx]) {
            if doc.plainTextForCopy(at: idx).range(of: query, options: .caseInsensitive) != nil {
                return true
            }
        }
        return false
    }

    /// AppKit gives its bar the whole width, and shows only a bar that is this view's own
    /// child: narrow it and fill the trailing strip behind `findScopeControl` so no seam shows.
    override func tile() {
        super.tile()
        MainActor.assumeIsolated {
            guard isFindBarVisible, let bar = findBarView, bar.superview === self else {
                if findScopeControl.superview != nil { findScopeControl.removeFromSuperview() }
                if findScopeBackdrop.superview != nil { findScopeBackdrop.removeFromSuperview() }
                return
            }
            // The bar needs its field and buttons; in a narrow pane symbols stand for the words.
            findScopeControl.showsWords = bounds.width > 460
            let size = findScopeControl.fittingSize
            let leadingPad: CGFloat = 6
            let trailingPad: CGFloat = 10
            let trailingWidth = size.width + leadingPad + trailingPad
            if findScopeBackdrop.superview !== self {
                addSubview(findScopeBackdrop, positioned: .above, relativeTo: bar)
            }
            if findScopeControl.superview !== self {
                addSubview(findScopeControl, positioned: .above, relativeTo: findScopeBackdrop)
            }
            bar.frame.size.width = max(0, bounds.width - trailingWidth)
            findScopeBackdrop.frame = CGRect(
                x: bar.frame.maxX,
                y: bar.frame.minY,
                width: max(0, bounds.width - bar.frame.maxX),
                height: bar.frame.height)
            findScopeBackdrop.appearance = appearance
            findScopeBackdrop.match(findBar: bar)
            let rowHeight = bar.frame.height <= 40 ? bar.frame.height : 32
            findScopeControl.frame = CGRect(
                x: bar.frame.maxX + leadingPad,
                y: bar.frame.minY + ((rowHeight - size.height) / 2).rounded(),
                width: size.width,
                height: size.height)
        }
    }

    let marks = TranscriptMarksView()
    private var promptStyleCancellable: AnyCancellable?
    private var revealEffectCancellable: AnyCancellable?
    /// Whether Settings' Text Reveal toggles drive this transcript (the playground pins its own).
    var followsRevealEffectPreference = true
    private var bottomContentInsetValue: CGFloat = 0
    private var topContentInsetValue: CGFloat = 0
    private var extraBottomScrollPaddingValue: CGFloat = 0
    private var lastClipHeight: CGFloat = 0
    /// Changes to the jump control are ignored with no height to judge them by.
    private var hadNoClipHeight = false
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
    /// When set, `TranscriptScrollView` observes window/responder/visibility changes
    /// and forwards transitions to `transcriptDocumentView.setPaneActive(_:forcePause:)`.
    var paneActivityProvider: (() -> PaneActivity)?
    private var lastPaneActivity: PaneActivity?
    /// Set by the representable before refreshing activity. SwiftUI keeps the transcript
    /// mounted at zero opacity behind Peek's result or a worker; AppKit still sees a visible view.
    var isContentVisible = true {
        didSet {
            guard oldValue != isContentVisible else { return }
            transcriptDocumentView.liveHeadingView?.isHidden = !isContentVisible
            notifyLatestChanged()
            liveHeadingMoved()
        }
    }
    /// What pauses this transcript's bottom-following: focus, or only being covered.
    var pausePolicy: TranscriptPausePolicy = .focus {
        didSet {
            guard pausePolicy != oldValue else { return }
            refreshPaneActiveState()
        }
    }

    /// The standard activity check for a session pane: visibility, coverage, and `pausePolicy`.
    /// `input` is the pane's composer, which counts as focus inside the pane.
    func evaluatePaneActivity(input: NSView?) -> PaneActivity {
        guard !isHiddenOrHasHiddenAncestor, let window else {
            return PaneActivity(isActive: false, isOnScreen: false, isCovered: false)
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
        guard onDropFiles != nil, PastedImage.canPaste(sender.draggingPasteboard) else { return [] }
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
    private let typographyTransform: ((TypographySnapshot) -> TypographySnapshot)?
    /// Set when this transcript sits inside another scroll view (an inspector card): a
    /// gesture it can't scroll any further goes to the outer one instead of stopping here.
    var forwardsEdgeScrollToOuter = false
    private var scrollGestureGoesOuter = false
    private var scrollGestureDecided = false

    var isJumpToBottomVisible: Bool { !jumpToBottomButton.isHidden }

    /// Hide the arrow while the pane's composer shows a toast, which can reach it in a narrow pane.
    func followComposerToast(_ toast: AnyPublisher<String?, Never>?) {
        composerToastCancellable = toast?
            .map { $0 != nil }
            .removeDuplicates()
            .sink { [weak self] showing in self?.isJumpToBottomSuppressed = showing }
        if toast == nil { isJumpToBottomSuppressed = false }
    }

    private weak var turnPane: SessionPane?
    private var turnSubscription: AnyCancellable?

    /// A parked transcript can be remounted in another presentation of the same pane.
    /// Bind only the native transcript; unrelated viewers use their floating jump arrow.
    func followTurn(in pane: SessionPane?) {
        // Another pane's turn is another session's: its heading must not stay.
        if turnPane !== pane { transcriptDocumentView.setTurnLive(false) { _ in NSView() } }
        turnPane = pane
        jumpControlInRow = (pane?.jumpControlRows ?? 0) > 0
        turnSubscription = pane?.composer.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncLiveTurn() }
        syncLiveTurn()
        notifyLatestChanged()
        liveHeadingMoved()
    }

    private func syncLiveTurn() {
        let document = transcriptDocumentView
        // Managing MCP servers must not displace a finished result or its scroll range.
        if let session = turnPane?.composer, session.isTurnRunning, !session.state.isOnlyMCPWork {
            document.setTurnLive(true) { model in
                model.spokenPhase = { [weak session] in session.map(LiveHeadingView.phase) ?? "Working" }
                let host = LiveHeadingHost(rootView: AnyView(
                    LiveHeadingView(session: session, model: model)))
                host.sizingOptions = []
                host.isHidden = !isContentVisible
                return host
            }
        } else {
            document.setTurnLive(false) { _ in NSView() }
        }
    }

    private var isLiveHeadingInView: Bool {
        let document = transcriptDocumentView
        guard isContentVisible, document.liveHeadingID != nil, let heading = document.liveHeadingView else { return false }
        let y = heading.frame.midY, clip = contentView.bounds
        return y >= clip.minY + contentInsets.top && y <= clip.maxY - contentInsets.bottom
    }

    /// The heading was placed or removed, or the transcript scrolled under it.
    private func liveHeadingMoved() {
        guard let pane = turnPane, isLiveHeadingInView != pane.headingSight.isInView else { return }
        // This can run inside a SwiftUI update.
        DispatchQueue.main.async { [weak self, weak pane] in
            // Another mount of the same pane speaks for it now.
            guard let pane, pane.transcriptScrollView == nil || pane.transcriptScrollView === self else { return }
            pane.headingSight.update(self?.turnPane === pane && self?.isLiveHeadingInView == true)
        }
    }

    var showsLatest: Bool { isContentVisible && jumpToBottomWanted && jumpControlInRow }

    private func notifyLatestChanged() {
        guard let pane = turnPane, pane.transcriptScrollView === self else { return }
        pcodeTranscriptLatestChanged.send(ObjectIdentifier(pane))
    }

    private func applyJumpToBottomVisibility() {
        notifyLatestChanged()
        jumpToBottomButton.isHidden = !jumpToBottomWanted || jumpControlInRow || isJumpToBottomSuppressed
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
        typography: Typography = .shared,
        theme: TranscriptTheme,
        allowsNoteDemotion: Bool = true,
        typographyTransform: ((TypographySnapshot) -> TypographySnapshot)? = nil
    ) {
        self.typographyTransform = typographyTransform
        self.transcriptDocumentView = TranscriptDocumentView(
            typography: typographyTransform?(typography.snapshot) ?? typography.snapshot,
            theme: theme)
        if !allowsNoteDemotion {
            self.transcriptDocumentView.demoteNotes = false
            self.transcriptDocumentView.foldsFinishedWork = false
        }
        let revealPrefs = TranscriptPreferences.shared
        self.transcriptDocumentView.reveals.look = .init(
            effect: revealPrefs.revealEffect,
            params: .effective(for: revealPrefs.revealEffect, tuned: revealPrefs.revealParams, accent: theme.accent),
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
        streamingThumb.isHidden = true
        addSubview(streamingThumb)

        marks.theme = theme
        marks.ticks = { [weak self] in self?.transcriptDocumentView.markTicks(height: $0) ?? [] }
        marks.onPick = { [weak self] in self?.transcriptDocumentView.jump(to: $0) }
        addSubview(marks)
        jumpToBottomButton.configure(symbol: "chevron.down", label: "Jump to bottom")
        jumpToBottomButton.isHidden = true
        jumpToBottomButton.target = self
        jumpToBottomButton.action = #selector(jumpToBottomPressed)
        jumpToBottomButton.applyTheme(theme)
        addSubview(jumpToBottomButton)

        returnToPreviousButton.isHidden = true
        returnToPreviousButton.configure(symbol: "chevron.up", label: "Return to previous position")
        returnToPreviousButton.target = self
        returnToPreviousButton.action = #selector(returnToPreviousPressed)
        returnToPreviousButton.applyTheme(theme)
        addSubview(returnToPreviousButton)

        transcriptDocumentView.onReturnToPreviousVisibilityChanged = { [weak self] visible in
            self?.returnToPreviousButton.isHidden = !visible
        }
        transcriptDocumentView.liveHeading.onPlaced = { [weak self] in self?.liveHeadingMoved() }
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
            self?.liveHeadingMoved()
        })

        subscribeTypography(typography)
        autoExpandCancellable = TranscriptPreferences.shared.$autoExpand
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] categories in
                self?.transcriptDocumentView.autoExpand = categories
            }
        preferencesCancellable = TranscriptPreferences.shared.$groupTools
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] grouped in
                self?.transcriptDocumentView.groupTools = grouped
            }
        if allowsNoteDemotion {
            demoteNotesCancellable = TranscriptPreferences.shared.$demoteNotes
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] demote in
                    self?.transcriptDocumentView.demoteNotes = demote
                }
            foldFinishedWorkCancellable = TranscriptPreferences.shared.$foldFinishedWork
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] fold in
                    self?.transcriptDocumentView.foldsFinishedWork = fold
                }
            foldSectionsCancellable = TranscriptPreferences.shared.$foldSections
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] fold in
                    self?.transcriptDocumentView.foldsSections = fold
                }
        }
        promptStyleCancellable = TranscriptPreferences.shared.$promptStyle
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] style in
                self?.transcriptDocumentView.promptStyle = style
            }
        let prefs = TranscriptPreferences.shared
        // `@Published` emits before the stored value changes, so use the emitted values.
        revealEffectCancellable = prefs.$revealBlurRise
            .combineLatest(prefs.$revealEdgeTint, prefs.$revealEffectOnBlocks, prefs.$revealParams)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] blur, tint, onBlocks, params in
                guard let self, self.followsRevealEffectPreference else { return }
                let effect = RevealEffect.from(blurRise: blur, edgeTint: tint)
                let doc = self.transcriptDocumentView
                doc.reveals.look = .init(
                    effect: effect, params: .effective(for: effect, tuned: params, accent: doc.theme.accent),
                    appliesToBlocks: onBlocks)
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
        let activity: PaneActivity
        if !isContentVisible {
            activity = PaneActivity(isActive: false, isOnScreen: false, isCovered: false)
        } else if let provider = paneActivityProvider {
            activity = provider()
        } else if let provider = isPaneActiveProvider {
            let active = provider()
            activity = PaneActivity(isActive: active, isOnScreen: active, isCovered: false)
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

    private var zoomTypography: Typography?
    private var pinch = TranscriptPinch()

    override func magnify(with event: NSEvent) {
        guard let typography = zoomTypography else { return super.magnify(with: event) }
        let size = pinch.update(size: typography.size, delta: Double(event.magnification), phase: event.phase)
        if size != typography.size { typography.size = size }
    }

    override func smartMagnify(with event: NSEvent) {
        let doc = transcriptDocumentView
        let point = doc.convert(event.locationInWindow, from: nil)
        guard let block = doc.magnifiedBlock(at: point) else { return super.smartMagnify(with: event) }
        WorkspacePreview.show(block, background: doc.theme.codeBackground, from: self)
    }

    func subscribeTypography(_ typography: Typography) {
        zoomTypography = typography
        typographyCancellable = typography.snapshotPublisher.sink { [weak self] snapshot in
            guard let self else { return }
            self.transcriptDocumentView.updateAppearance(
                typography: self.typographyTransform?(snapshot) ?? snapshot,
                theme: self.transcriptDocumentView.theme)
        }
    }

    func applyTheme(_ theme: TranscriptTheme) {
        appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        findScopeBackdrop.appearance = appearance
        findScopeBackdrop.updateColors()
        marks.theme = theme
        jumpToBottomButton.applyTheme(theme)
        returnToPreviousButton.applyTheme(theme)
        bottomDissolveView.applyTheme(theme)
    }

    @objc private func returnToPreviousPressed() {
        transcriptDocumentView.returnToPreviousPosition()
    }

    @objc func jumpToBottomPressed() {
        transcriptDocumentView.onWillJump?()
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

    /// Whether `⌘E` should load the transcript's selection into Find (either when the transcript
    /// owns focus, or when focus is in the composer with no composer selection).
    private func canUseSelectionForFindFromShortcut(firstResponder: NSResponder?) -> Bool {
        guard transcriptDocumentView.canUseSelectionForFind else { return false }
        if let view = firstResponder as? NSView, view === self || view.isDescendant(of: self) {
            return true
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
            if chars == "g", textFinder.validateAction(.nextMatch) {
                textFinder.performAction(.nextMatch)
                return true
            }
            if chars == "e", canUseSelectionForFindFromShortcut(firstResponder: window.firstResponder) {
                transcriptDocumentView.selectionForFind(nil)
                return true
            }
        } else if flags == [.command, .shift],
                  let chars = event.charactersIgnoringModifiers?.lowercased(),
                  chars == "g",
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
                transcriptDocumentView.followAgainIfHeldAnswerFits()
                transcriptDocumentView.wakeRevealIfVisible()
            }
            transcriptDocumentView.refreshJumpToBottomVisibility()
        } else if clipHeight > 0, hadNoClipHeight {
            transcriptDocumentView.refreshJumpToBottomVisibility()
        }
        hadNoClipHeight = clipHeight <= 0
        lastTopEdgeInWindow = topEdge
        transcriptDocumentView.resolvePendingAnswerReveal()
        let dissolveH: CGFloat = 28
        let bottomOffset = bottomContentInsetValue
        let dissolveY: CGFloat = isFlipped ? (bounds.height - bottomOffset - dissolveH) : bottomOffset
        bottomDissolveView.frame = CGRect(x: 0, y: dissolveY, width: bounds.width, height: dissolveH)

        let viewport = contentView.frame
        // Beside the scrollbar, which keeps its own edge.
        let bar = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay)
        marks.frame = CGRect(
            x: viewport.maxX - bar - TranscriptMarksView.width,
            y: isFlipped ? viewport.minY + topContentInsetValue : viewport.minY + bottomContentInsetValue,
            width: TranscriptMarksView.width,
            height: max(0, viewport.height - topContentInsetValue - bottomContentInsetValue))
        marks.refresh()
        let side = TranscriptNavigationButton.side
        let x = userInterfaceLayoutDirection == .rightToLeft ? viewport.minX + 20 : viewport.maxX - side - 20
        let top = topContentInsetValue + 12
        let y = isFlipped ? viewport.minY + top : viewport.maxY - side - top
        returnToPreviousButton.frame = CGRect(x: x, y: y, width: side, height: side)
        let bottom = bottomOffset + 14
        let jumpY = isFlipped ? bounds.height - bottom - side : bottom
        jumpToBottomButton.frame = CGRect(x: x, y: jumpY, width: side, height: side)
        // The viewport can shrink or grow over the heading without scrolling.
        liveHeadingMoved()
    }
}

/// SwiftUI bridge hosting `TranscriptScrollView` with explicit `NSAppearance` forwarding
/// and optional live streaming replay (`1×` or `4×`).
struct TranscriptRepresentable: FillingRepresentable {
    let sessionID: String
    let turns: [PeekTurn]
    let theme: TranscriptTheme
    let typography: Typography
    let pinToBottom: Bool
    let replayActive: Bool
    let replaySpeed: Double
    let onReplayFinished: (() -> Void)?
    /// Offers "Fork into New Session…" on each turn (turn ID, turn number, prompt excerpt).
    let onForkSessionFromTurn: ((String, Int?, String) -> Void)?

    init(
        sessionID: String,
        turns: [PeekTurn],
        theme: TranscriptTheme,
        typography: Typography = .shared,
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

    func makeNSView(context: Context) -> TranscriptScrollView {
        let scrollView = TranscriptScrollView(typography: typography, theme: theme)
        scrollView.transcriptDocumentView.menus.onForkSessionFromTurn = onForkSessionFromTurn
        let initialThinking = ThinkingVisibility.initialVisibility(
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
            let items = TranscriptItem.flatten(turns: turns)
            scrollView.transcriptDocumentView.setItems(items, pinToBottom: pinToBottom)
        }
        return scrollView
    }

    func updateNSView(_ nsView: TranscriptScrollView, context: Context) {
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
                let initialThinking = ThinkingVisibility.initialVisibility(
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
                    let items = TranscriptItem.flatten(turns: turns)
                    nsView.transcriptDocumentView.setItems(items, pinToBottom: pinToBottom)
                } else {
                    coord.replayCompletedNaturally = false
                }
            }
        }
    }

    static func dismantleNSView(_ nsView: TranscriptScrollView, coordinator: Coordinator) {
        coordinator.stopReplay()
    }

    final class Coordinator {
        var lastSessionID: String = ""
        var lastTurnCount: Int = 0
        var lastTurnBlockCount: Int = 0
        var lastTheme: TranscriptTheme?
        var lastTypographySnapshot: TypographySnapshot?
        var lastTypographyObjectID: ObjectIdentifier?
        var lastReplayActive: Bool = false
        var lastReplaySpeed: Double = 1.0
        var replayCompletedNaturally: Bool = false
        private var replayer: TranscriptStreamReplayer?

        func startReplay(
            turns: [PeekTurn],
            speedMultiplier: Double,
            documentView: TranscriptDocumentView,
            onComplete: (() -> Void)?
        ) {
            stopReplay()
            replayCompletedNaturally = false
            let r = TranscriptStreamReplayer(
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
