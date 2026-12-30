import AppKit
import AVKit
import PDFKit
import QuickLookUI

/// The large view: one file from an answer over the dimmed conversation, with the answer's
/// others an arrow key away. A click outside it, or Escape, goes back to the text.
final class MediaViewer: NSView {
    private let files: [URL]
    private let titles: [String?]
    private let rowIDs: [String?]
    private var index: Int
    /// Borrowed from a clip already playing in the answer, so it carries on where it was.
    private var borrowed: MediaPlayer?
    private let ask: ((ComposerQuote) -> Void)?
    private let onReveal: ((String) -> Void)?
    /// Opens a page's HTML where the conversation opens files.
    private let showSource: ((URL) -> Void)?
    /// Set by whoever put it on screen.
    var onDismiss: () -> Void = {}

    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let header = NSStackView()
    private lazy var playSlideshowButton = MediaIconButton("play.fill", "Play slideshow") { [weak self] in
        self?.toggleAutoPlay()
    }
    private lazy var revealButton = MediaIconButton("text.alignleft", "Show in conversation") { [weak self] in
        self?.revealCurrent()
    }
    private lazy var askButton = MediaIconButton("text.bubble", "Add to Message") { [weak self] in self?.askAbout() }
    private(set) lazy var areaButton = MediaIconButton("rectangle.dashed", "Add part of this to message (drag a box)") { [weak self] in
        self?.toggleArea()
    }
    private lazy var sourceButton = MediaIconButton("chevron.left.forwardslash.chevron.right", "View Source") { [weak self] in
        self?.viewSource()
    }
    private lazy var browserButton = MediaIconButton("safari", "Open in Browser") { [weak self] in
        guard let self else { return }
        WebPage.openInBrowser(file)
    }
    private lazy var trimButton = MediaIconButton("scissors", "Trim and save a copy") { [weak self] in self?.trim() }
    private lazy var moreButton = MediaIconButton("ellipsis", "More") { [weak self] in self?.showMenu() }
    private lazy var closeButton = MediaIconButton("xmark", "Close") { [weak self] in self?.onDismiss() }
    private lazy var previous = MediaIconButton("chevron.left", "Previous") { [weak self] in self?.navigate(-1) }
    private lazy var next = MediaIconButton("chevron.right", "Next") { [weak self] in self?.navigate(1) }
    private(set) var filmstrip: SlideshowFilmstripView?
    private var slideshowTimer: Timer?
    private(set) var isAutoPlaying = false
    private var stage: NSView?
    /// A clip's controls, under it.
    private(set) var bar: MediaPlayerBar?
    /// AVKit's trimming handles, in the bar's place: a player of their own on the same clip,
    /// since AVKit draws them over the picture.
    private(set) var trimmer: AVPlayerView?
    /// Shown while the reader draws a box to ask about.
    private(set) var area: AreaSelector?
    /// The picture showing, at the size it was read, and the paper behind it.
    private var picture: (image: CGImage, backing: NSColor?)?
    private var text: PictureText?
    /// One file is read at a time, and one stepped past is not read at all.
    private static let reader = DispatchQueue(label: "pcode.media-viewer", qos: .userInitiated)
    private var reading: DispatchWorkItem?
    private var naturalSize: CGSize?
    /// How big the reader made it, where 1 is the size it opened at. A picture has its own zoom.
    private var scale: CGFloat = 1
    /// The sizes there is room for, as last laid out.
    private var scales: ClosedRange<CGFloat> = 1...1
    /// Its edges, for sizing it by hand.
    let resizer = MediaResizer()
    /// Where the clip was when the trim began, which rewinds it; nil when not trimming.
    private var trimmingFrom: CMTime?
    private var keyMonitor: Any?

    private var file: URL { files[index] }
    var player: MediaPlayer? { (stage as? AVPlayerView)?.player as? MediaPlayer }
    /// What fills the middle, for tests.
    var shown: (file: URL, view: NSView?) { (file, stage) }

    init(
        files: [URL], index: Int, player: MediaPlayer?, ask: ((ComposerQuote) -> Void)?,
        titles: [String?] = [],
        rowIDs: [String?] = [],
        onReveal: ((String) -> Void)? = nil,
        showSource: ((URL) -> Void)? = nil,
        comparison: ComparisonStage? = nil,
        clips: (spec: ComparisonSpec, sizes: [CGSize?], player: MediaPlayer)? = nil
    ) {
        self.files = files
        self.titles = titles
        self.rowIDs = rowIDs
        self.index = index
        borrowed = player
        self.ask = ask
        self.onReveal = onReveal
        self.showSource = showSource
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .white
        title.lineBreakMode = .byTruncatingMiddle
        title.maximumNumberOfLines = 1
        title.cell?.truncatesLastVisibleLine = true
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        detail.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        detail.textColor = .white.withAlphaComponent(0.65)
        detail.lineBreakMode = .byTruncatingTail
        detail.maximumNumberOfLines = 1
        detail.cell?.truncatesLastVisibleLine = true
        detail.setContentCompressionResistancePriority(.init(100), for: .horizontal)
        detail.setContentHuggingPriority(.init(200), for: .horizontal)
        header.orientation = .horizontal
        header.spacing = 8
        let gap = NSView()
        gap.setContentHuggingPriority(.init(1), for: .horizontal)
        layoutControl.isHidden = true
        playSlideshowButton.isHidden = true
        revealButton.isHidden = true
        sourceButton.isHidden = true
        browserButton.isHidden = true
        let headerControls: [NSView] = [
            layoutControl, playSlideshowButton, revealButton, askButton, areaButton,
            trimButton, sourceButton, browserButton, moreButton, closeButton,
        ]
        for control in headerControls {
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        for view in [title, detail, gap] + headerControls {
            header.addArrangedSubview(view)
        }
        askButton.isHidden = ask == nil
        for view in [header, previous, next] { addSubview(view) }
        resizer.onBegin = { [weak self] in self?.shownScale ?? 1 }
        resizer.onResize = { [weak self] in self?.resize(to: $0) }
        previous.isHidden = files.count < 2
        next.isHidden = files.count < 2
        // Tab goes round the buttons here, and VoiceOver stays off the covered conversation.
        let ring = [self, layoutControl, playSlideshowButton, revealButton, askButton, areaButton, trimButton, sourceButton, browserButton, moreButton, closeButton, previous, next]
        for (view, following) in zip(ring, ring.dropFirst() + [self]) { view.nextKeyView = following }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityModal(true)
        if let comparison {
            load(comparison)
        } else if let clips {
            load(clips.spec, sizes: clips.sizes, player: clips.player)
        } else {
            if files.count > 1 {
                let strip = SlideshowFilmstripView(style: .overlay)
                let items = files.enumerated().map { i, url in
                    SlideshowItem(file: url, label: titles.indices.contains(i) ? titles[i] : nil)
                }
                strip.setItems(items, selected: index)
                strip.onSelect = { [weak self] target in
                    self?.stopAutoPlay()
                    self?.jump(to: target)
                }
                addSubview(strip)
                filmstrip = strip
                playSlideshowButton.isHidden = false
            }
            load()
        }
    }

    /// Two pictures at once, instead of `files` one at a time.
    private var comparison: ComparisonStage?
    private let layoutControl = ComparisonLayoutControl()

    convenience init(comparison: ComparisonStage, ask: ((ComposerQuote) -> Void)?) {
        self.init(files: comparison.spec.files, index: 0, player: nil, ask: ask, comparison: comparison)
    }

    /// Two clips played as one.
    private var clips: ComparisonSpec?

    convenience init(clips spec: ComparisonSpec, sizes: [CGSize?], player: MediaPlayer, ask: ((ComposerQuote) -> Void)?) {
        self.init(files: spec.files, index: 0, player: nil, ask: ask, clips: (spec, sizes, player))
    }

    private func load(_ spec: ComparisonSpec, sizes: [CGSize?], player: MediaPlayer) {
        clips = spec
        name(spec)
        detail.stringValue = "← and → step through the frames"
        naturalSize = ClipPair.size(sizes)
        MediaPlayer.pauseOthers(than: player)
        let stage = ClipComparisonStage(spec, sizes: sizes)
        stage.player = player
        show(stage)
        showBar(for: player, isExact: true)
    }

    /// What each side shows, over the pictures, when the answer says.
    private(set) var captions: [ComparisonCaption] = []
    private var captioned: ComparisonSpec?

    private func name(_ spec: ComparisonSpec) {
        title.stringValue = spec.title
        if spec.isDescribed {
            captioned = spec
            captions = spec.sides.map {
                ComparisonCaption($0, foreground: .white, secondary: .white.withAlphaComponent(0.65), alignment: .center)
            }
            captions.forEach(addSubview)
        }
        setAccessibilityLabel(title.stringValue)
        for view in [trimButton, areaButton, moreButton, previous, next] { view.isHidden = true }
    }

    private func load(_ comparison: ComparisonStage) {
        self.comparison = comparison
        name(comparison.spec)
        let layouts = ComparisonLayout.available(for: comparison.spec.sides.count)
        layoutControl.isHidden = !ComparisonView.canChoose(comparison.sizes)
        layoutControl.appearance = NSAppearance(named: .darkAqua)
        if !comparison.spec.isPair {
            let strip = SlideshowFilmstripView(style: .overlay)
            strip.setItems(
                comparison.spec.sides.map { SlideshowItem(file: $0.file, label: $0.label) },
                selected: comparison.activeIndex)
            strip.onSelect = { [weak self, weak comparison] target in
                self?.stopAutoPlay()
                comparison?.selectSlide(target)
            }
            addSubview(strip)
            filmstrip = strip
        }
        let refreshChrome: () -> Void = { [weak self, weak comparison] in
            guard let self, let comparison else { return }
            self.updateComparisonChrome(comparison, layouts: layouts)
        }
        comparison.onArrange = { [weak self] in
            self?.stopAutoPlay()
            refreshChrome()
        }
        comparison.onSlideChange = refreshChrome
        comparison.onFlip = { [weak self] in self?.showCaptions() }
        refreshChrome()
        show(comparison)
    }

    /// With one picture on screen, only its header is about what the reader sees.
    private func showCaptions() {
        guard let comparison else { return }
        for (caption, isShown) in zip(captions, comparison.shownSides) { caption.isHidden = !isShown }
    }

    private func updateComparisonChrome(_ comparison: ComparisonStage, layouts: [ComparisonLayout]) {
        showCaptions()
        needsLayout = true
        layoutControl.show(comparison.arrangement, layouts: layouts) { [weak comparison] in comparison?.pick($0) }
        let shapes = comparison.sizes.map { $0.map { "\(Int($0.width)) × \(Int($0.height))" } ?? "missing" }
        if comparison.spec.isPair {
            detail.stringValue = (shapes[0] == shapes[1] ? shapes[0] : "sizes differ: \(shapes[0]) and \(shapes[1])")
                + " · ← and → flip between them"
        } else {
            let unique = Set(shapes)
            let shapeText = unique.count == 1 ? shapes[0] : "sizes vary"
            let isSlideshow = comparison.arrangement == .slideshow
            let place = isSlideshow ? "\(comparison.activeIndex + 1) of \(comparison.spec.sides.count)" : "\(comparison.spec.sides.count) images"
            detail.stringValue = "\(shapeText) · \(place) · ← and → step"
            previous.isHidden = !isSlideshow
            next.isHidden = !isSlideshow
            playSlideshowButton.isHidden = !isSlideshow
            filmstrip?.isHidden = !isSlideshow
            filmstrip?.select(comparison.activeIndex, animated: true)
            if isSlideshow {
                title.stringValue = comparison.spec.sides[comparison.activeIndex].label
            } else {
                title.stringValue = comparison.spec.title
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        slideshowTimer?.invalidate()
        keyMonitor.map(NSEvent.removeMonitor)
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// Stop whatever is playing or loaded.
    func close() {
        stopAutoPlay()
        teardownStage()
    }

    private func teardownStage() {
        reading?.cancel()
        endArea()
        picture = nil
        text = nil
        // A trim moves the clip about; go back to where it was before one.
        player?.leave(at: trimmingFrom)
        trimmingFrom = nil
        removeTrimmer()
        bar?.player = nil
        bar?.removeFromSuperview()
        bar = nil
        (stage as? AVPlayerView)?.player = nil
        (stage as? QLPreviewView)?.close()
        (stage as? WebPageView)?.close()
        stage?.removeFromSuperview()
        stage = nil
    }

    // MARK: Showing a file

    private var pendingFade = false

    private func load(animated: Bool = false) {
        teardownStage()
        pendingFade = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let customTitle = titles.indices.contains(index) ? titles[index] : nil
        let displayTitle = (customTitle?.isEmpty == false) ? customTitle! : file.lastPathComponent
        title.stringValue = displayTitle
        setAccessibilityLabel(displayTitle)
        let currentRowID = rowIDs.indices.contains(index) ? rowIDs[index] : nil
        revealButton.isHidden = onReveal == nil || currentRowID == nil
        filmstrip?.select(index, animated: animated)
        toolTip = nil
        trimButton.isHidden = true
        areaButton.isHidden = true
        MediaPlayer.pauseOthers(than: borrowed)
        naturalSize = nil
        scale = 1
        showDetail(nil)
        let kind = MarkdownImage.Kind(file)
        sourceButton.isHidden = kind != .page
        browserButton.isHidden = kind != .page
        switch kind {
        case .image, .vector:
            let zoom = ZoomView()
            zoom.onMove = { [weak self] in self?.placeResizer() }
            show(zoom)
            loadPicture(into: zoom)
        case .video, .audio:
            // A borrowed one is playing, or paused on the frame the reader stopped at: leave it so.
            let borrowed = borrowed
            self.borrowed = nil
            guard let player = borrowed ?? MediaPlayer(file) else { return showQuickLook() }
            let view = kind == .audio ? AVPlayerView() : ClipPlayerView()
            view.controlsStyle = kind == .audio ? .inline : .none
            view.player = player
            if borrowed == nil { player.play() }
            show(view)
            if kind == .video { showBar(for: player) }
            describe()
            trimButton.isHidden = kind != .video
            areaButton.isHidden = ask == nil || kind != .video
        case .pdf:
            let view = PDFView()
            view.autoScales = true
            view.backgroundColor = .clear
            show(view)
            read { MarkdownImage.document($0) } then: { viewer, document in
                guard let document else { return viewer.showQuickLook() }
                view.document = document
                viewer.showDetail(MarkdownImage.detail(document))
            }
        case .page:
            // Read before it shows: a web view starts white, which would flash over the scrim.
            let holder = NSView()
            show(holder)
            read { MarkdownImage.pageData($0) } then: { viewer, page in
                guard let page else { return viewer.showQuickLook() }
                let view = WebPageView(page)
                view.onStop = { [weak viewer, weak view] in
                    guard let viewer, viewer.stage === view else { return }
                    viewer.showDetail("This page stopped working")
                }
                viewer.show(view)
                viewer.showDetail(MarkdownImage.detail(viewer.file))
            }
        case .other:
            showQuickLook()
        }
    }

    /// Read from the file away from the main thread. `then` runs only if it is still showing.
    private func read<Value>(
        _ body: @escaping (URL) -> Value, then: @escaping (MediaViewer, Value) -> Void
    ) {
        reading?.cancel()
        let file = file, stage = stage
        let work = DispatchWorkItem { [weak self] in
            let value = body(file)
            DispatchQueue.main.async {
                guard let self, let stage, self.stage === stage else { return }
                then(self, value)
            }
        }
        reading = work
        Self.reader.async(execute: work)
    }

    private func show(_ view: NSView) {
        stage?.removeFromSuperview()
        stage = view
        nextKeyView = view
        view.nextKeyView = layoutControl
        view.wantsLayer = true
        view.layer?.cornerRadius = 8
        view.layer?.masksToBounds = true
        addSubview(view, positioned: .below, relativeTo: header)
        // Under the controls, which come right after the picture.
        addSubview(resizer, positioned: .above, relativeTo: view)
        needsLayout = true
        // Someone stepping with Next on the keyboard stays on that button.
        if let window, !(window.firstResponder is MediaIconButton) { window.makeFirstResponder(focusTarget) }
    }

    private func showBar(for player: MediaPlayer, isExact: Bool = false) {
        let made = MediaPlayerBar()
        made.isExact = isExact
        // Over the scrim, which is dark whatever the window is.
        made.appearance = NSAppearance(named: .darkAqua)
        made.wantsLayer = true
        made.layer?.backgroundColor = NSColor(white: 0.16, alpha: 1).cgColor
        made.layer?.cornerRadius = 8
        made.player = player
        addSubview(made, positioned: .below, relativeTo: header)
        bar = made
        let ring = [stage].compactMap { $0 } + made.controls + [layoutControl]
        for (view, following) in zip(ring, ring.dropFirst()) { view.nextKeyView = following }
    }

    /// A player steps frames with the arrow keys and pauses with Space.
    /// A page has fields to type in, but takes the arrows too, so among other files it waits for
    /// a click.
    var focusTarget: NSView {
        let takesKeys = stage is AVPlayerView || stage is PDFView || (stage is WebPageView && files.count == 1)
        return takesKeys ? stage ?? self : self
    }

    private func showQuickLook() {
        guard let view = QLPreviewView(frame: .zero, style: .normal) else { return }
        view.previewItem = file as NSURL
        show(view)
        describe()
    }

    private func loadPicture(into zoom: ZoomView) {
        // A drawing is made as big as it is asked for; a photo is only as big as it is.
        let isVector = MarkdownImage.Kind(file) == .vector
        read { file in
            let picture = MarkdownImage.thumbnail(file, maxPixels: isVector ? 4096 : 8192)
            return (size: MarkdownImage.naturalSize(file), picture: picture,
                    ink: picture.flatMap(\.inkLightness), frames: MarkdownImage.animation(file))
        } then: { viewer, read in
            guard let size = read.size, let picture = read.picture else { return viewer.showQuickLook() }
            viewer.naturalSize = size
            let backing = MarkdownImageButton.backing(inkLightness: read.ink, isDark: true)
            if viewer.pendingFade {
                viewer.pendingFade = false
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.18
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                zoom.layer?.add(fade, forKey: "slideFade")
            }
            zoom.show(picture, size: size, frames: read.frames, backing: backing)
            viewer.picture = (picture, backing)
            // Words in a moving picture would not stay where they were read.
            if read.frames == nil, let text = PictureText(picture) {
                viewer.text = text
                zoom.add(text)
            }
            if viewer.ask != nil {
                viewer.areaButton.isHidden = false
                zoom.onFittedDrag = { [weak viewer] in viewer?.dragArea($0, from: $1) }
            }
            viewer.showDetail(isVector ? "SVG" : "\(picture.width) × \(picture.height)")
            viewer.needsLayout = true
        }
    }

    /// Fill in the size of the video and how long the file is, once read.
    private func describe() {
        read { file in
            (size: MarkdownImage.Kind(file) == .video ? MarkdownImage.naturalSize(file) : nil,
             detail: MarkdownImage.detail(file))
        } then: { viewer, read in
            viewer.naturalSize = read.size
            let shape = read.size.map { "\(Int($0.width)) × \(Int($0.height))" }
            viewer.showDetail([shape, read.detail].compactMap { $0 }.joined(separator: " · "))
            viewer.needsLayout = true
        }
    }

    private func showDetail(_ text: String?) {
        let place = files.count > 1 ? "\(index + 1) of \(files.count)" : nil
        detail.stringValue = [text, place].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        needsLayout = true
    }

    private func navigate(_ by: Int) {
        stopAutoPlay()
        if let comparison, !comparison.spec.isPair {
            comparison.step(by)
        } else {
            step(by)
        }
    }

    private func step(_ by: Int) {
        guard files.count > 1 else { return }
        index = (index + by + files.count) % files.count
        load(animated: true)
    }

    func jump(to target: Int) {
        guard files.indices.contains(target), target != index else { return }
        index = target
        load(animated: true)
    }

    private func revealCurrent() {
        guard let onReveal, rowIDs.indices.contains(index), let rowID = rowIDs[index] else { return }
        onDismiss()
        onReveal(rowID)
    }

    func toggleAutoPlay() {
        if isAutoPlaying { stopAutoPlay() } else { startAutoPlay() }
    }

    private func startAutoPlay() {
        let canPlay = (comparison != nil && !comparison!.spec.isPair && comparison!.arrangement == .slideshow)
            || (comparison == nil && clips == nil && files.count > 1)
        guard canPlay else { return }
        isAutoPlaying = true
        updateAutoPlayButton()
        resumeAutoPlayTimer()
    }

    private func resumeAutoPlayTimer() {
        slideshowTimer?.invalidate()
        slideshowTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isAutoPlaying else { return }
                if let comparison = self.comparison, !comparison.spec.isPair, comparison.arrangement == .slideshow {
                    comparison.step(1)
                } else if self.comparison == nil && self.clips == nil && self.files.count > 1 {
                    if let player = self.player, player.rate != 0 { return }
                    if (self.stage as? WebPageView)?.isFocused == true { return }
                    self.step(1)
                } else {
                    self.stopAutoPlay()
                }
            }
        }
    }

    private func stopAutoPlay() {
        slideshowTimer?.invalidate()
        slideshowTimer = nil
        if isAutoPlaying {
            isAutoPlaying = false
            updateAutoPlayButton()
        }
    }

    private func updateAutoPlayButton() {
        let symbol = isAutoPlaying ? "pause.fill" : "play.fill"
        let tip = isAutoPlaying ? "Pause slideshow" : "Play slideshow"
        playSlideshowButton.show(symbol, tip)
    }

    // MARK: Layout and input

    static let headerTopInset: CGFloat = 16
    static let headerHeight: CGFloat = 28
    private static let filmstripGap: CGFloat = 12

    /// Exposed for layout verification tests.
    var headerFrame: CGRect { header.frame }
    var isDetailHidden: Bool { detail.isHidden }

    override func layout() {
        super.layout()
        let topInset = max(Self.headerTopInset, safeAreaInsets.top + 8)
        let headerWidth = max(0, bounds.width - 32)
        header.frame = CGRect(x: 16, y: topInset, width: headerWidth, height: Self.headerHeight)
        updateHeaderCrowding(forWidth: headerWidth)
        var stageTop = header.frame.maxY + 10
        // At the top, near the title bar button that opens a session's attachments.
        if let filmstrip, !filmstrip.isHidden {
            let width = filmstrip.idealWidth(maxWidth: max(1, bounds.width - 64))
            filmstrip.frame = CGRect(
                x: floor((bounds.width - width) / 2), y: stageTop,
                width: width, height: filmstrip.style.height)
            stageTop = filmstrip.frame.maxY + Self.filmstripGap
        }
        let showsNav = !previous.isHidden || !next.isHidden
        let side: CGFloat = showsNav ? 48 : 20
        var area = CGRect(
            x: side, y: stageTop,
            width: max(1, bounds.width - side * 2),
            height: max(1, bounds.height - stageTop - 20))
        placeCaptions(over: &area)
        previous.frame = CGRect(x: 12, y: area.midY - 14, width: 24, height: 28)
        next.frame = CGRect(x: bounds.width - 36, y: area.midY - 14, width: 24, height: 28)
        let stageFrame = stageFrame(in: area)
        stage?.frame = stageFrame
        // Zoomed as much as its frame grew, a page keeps every line as it was.
        if let page = stage as? WebPageView, page.pageZoom != shownScale { page.pageZoom = shownScale }
        if let controls = trimmer ?? bar {
            // A narrow clip's may be wider than it: there is room beside it here.
            let width = min(area.width, max(Self.leastControlsWidth, stageFrame.width))
            controls.frame = CGRect(
                x: (stageFrame.midX - width / 2).rounded(), y: stageFrame.maxY + Self.controlsGap,
                width: width, height: controlsHeight)
        }
        if let selector = self.area, let stage {
            selector.frame = bounds
            selector.limits = showing(in: stage)
            if selector.area.map({ !selector.limits.contains($0) }) == true { selector.clear() }
        }
        placeResizer()
    }

    private static let controlsGap: CGFloat = 6
    private static let leastControlsWidth: CGFloat = 440
    private var controlsHeight: CGFloat { trimmer == nil ? MediaPlayerBar.height : 76 }

    // MARK: Sizing

    private static let leastWidth: CGFloat = 160

    /// The size on screen, as a multiple of the one it opened at.
    private var shownScale: CGFloat {
        if let zoom = stage as? ZoomView { return zoom.scale }
        return min(scales.upperBound, max(scales.lowerBound, scale))
    }

    /// Whether there is something to size: read, on its own, and not being trimmed or marked.
    private var canResize: Bool {
        guard comparison == nil, trimmer == nil, area == nil else { return false }
        switch stage {
        case is ZoomView: return picture != nil
        case is AVPlayerView: return naturalSize != nil
        case is WebPageView, is PDFView, is QLPreviewView: return true
        default: return false
        }
    }

    /// Only what is showing changes size: the conversation under it stays as it was.
    private func resize(to wanted: CGFloat) {
        guard canResize else { return }
        if let zoom = stage as? ZoomView { return zoom.zoom(by: wanted / zoom.scale) }
        scale = min(scales.upperBound, max(scales.lowerBound, wanted))
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    private func placeResizer() {
        resizer.isHidden = !canResize
        guard !resizer.isHidden, let stage else { return }
        // A clip's frame has its shape, and is there before AVKit knows where the picture goes.
        resizer.content = stage is AVPlayerView ? stage.frame : showing(in: stage)
    }

    /// Prioritize the title and action buttons over the secondary detail caption in narrow widths.
    private func updateHeaderCrowding(forWidth width: CGFloat) {
        let controls: [NSView] = [
            layoutControl, playSlideshowButton, revealButton, askButton, areaButton,
            trimButton, sourceButton, browserButton, moreButton, closeButton,
        ].filter { !$0.isHidden }
        let regularSpacing: CGFloat = 8
        let compactSpacing: CGFloat = 4
        let controlsWidth = controls.reduce(CGFloat(0)) { partial, view in
            let w = view.fittingSize.width
            return partial + (w > 0 ? w : 28)
        }
        let controlGaps = CGFloat(max(0, controls.count - 1)) * regularSpacing
        let availableForText = max(0, width - controlsWidth - controlGaps - 16)
        let titleNatural = ceil(title.intrinsicContentSize.width)
        let detailNatural = detail.stringValue.isEmpty ? 0 : ceil(detail.intrinsicContentSize.width)
        let minReadableTitle = min(titleNatural, 140)
        let showsDetail = detailNatural > 0
            && availableForText >= minReadableTitle + regularSpacing + min(detailNatural, 80)
        detail.isHidden = !showsDetail
        header.spacing = availableForText < 180 ? compactSpacing : regularSpacing
    }

    /// Where what is showing goes in `whole`; `isSized` false leaves out how big the reader made it.
    private func stageFrame(in whole: CGRect, isSized: Bool = true) -> CGRect {
        var size: CGSize
        var area = whole
        if bar != nil { area.size.height = max(1, area.height - controlsHeight - Self.controlsGap) }
        switch stage {
        // Zoomed in, a picture may use all the room there is.
        case is ZoomView, is ComparisonStage: return area
        case is AVPlayerView where MarkdownImage.Kind(file) == .audio:
            size = CGSize(width: min(520, area.width), height: 64)
        case is AVPlayerView:
            guard let naturalSize else { return area }
            size = MarkdownImage.enlarged(naturalSize, in: area.size)
        case let page as WebPageView:
            // At the size it asks for, never scaled: a page too large for the window scrolls.
            size = CGSize(
                width: min(page.namedSize?.width ?? 1400, area.width),
                height: min(page.namedSize?.height ?? area.height, area.height))
        default: size = CGSize(width: min(1000, area.width), height: area.height)
        }
        if isSized {
            // A document has more above and below, so it can grow with its height full.
            let isDocument = !(stage is AVPlayerView || stage is WebPageView)
            let most = min(area.width / size.width, isDocument ? .infinity : area.height / size.height)
            scales = min(1, max(0.25, Self.leastWidth / size.width))...max(1, most)
            size = CGSize(
                width: min(area.width, (size.width * shownScale).rounded(.up)),
                height: min(area.height, (size.height * shownScale).rounded(.up)))
        }
        return CGRect(
            x: (area.midX - size.width / 2).rounded(), y: (area.midY - size.height / 2).rounded(),
            width: size.width, height: size.height)
    }

    /// Each header over its picture, or its share of a frame, which `area` then starts below.
    private func placeCaptions(over area: inout CGRect) {
        guard let captioned else { return }
        var bottom = area.minY
        switch comparison?.arrangement {
        case .stacked:
            // In the order of the pictures below.
            for (caption, side) in zip(captions, captioned.sides) {
                let height = ComparisonCaption.height(side, width: area.width)
                caption.frame = CGRect(x: area.minX, y: bottom, width: area.width, height: height)
                bottom += height + 6
            }
            bottom += 4
        case .slideshow:
            // One shows at a time, with room for the longest: a step must not move the picture.
            let height = captioned.sides.map { ComparisonCaption.height($0, width: area.width) }.max() ?? 0
            for caption in captions {
                caption.frame = CGRect(x: area.minX, y: area.minY, width: area.width, height: height)
            }
            bottom += height + 10
        case .slider, .sideBySide, nil:
            let count = CGFloat(captions.count), gap: CGFloat = 24
            // Clips keep to the middle, and their headers with them.
            let across = clips == nil ? area.width : min(area.width, max(240 * count, stageFrame(in: area, isSized: false).width))
            let width = max(1, (across - gap * (count - 1)) / count)
            let height = captioned.sides.map { ComparisonCaption.height($0, width: width) }.max() ?? 0
            for (index, caption) in captions.enumerated() {
                caption.frame = CGRect(
                    x: area.midX - across / 2 + CGFloat(index) * (width + gap), y: area.minY, width: width, height: height)
            }
            bottom += height + 10
        }
        area.size.height = max(1, area.maxY - bottom)
        area.origin.y = bottom
    }

    override func mouseDown(with event: NSEvent) {
        // Players and documents pass on clicks they don't use, and a missed trim handle is not
        // a click outside. A picture only passes on the ones beside it.
        let point = convert(event.locationInWindow, from: nil)
        if let stage, !(stage is ZoomView), !(stage is ComparisonStage), stage.frame.contains(point) { return }
        if trimmer?.frame.contains(point) == true { return }
        if let filmstrip, !filmstrip.isHidden, filmstrip.frame.contains(point) { return }
        onDismiss()
    }
    override func cancelOperation(_ sender: Any?) { onDismiss() }
    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else { return }
        resize(to: shownScale * (1 + event.scrollingDeltaY / 100))
    }
    override func magnify(with event: NSEvent) { resize(to: shownScale * (1 + event.magnification)) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopAutoPlay() }
        keyMonitor.map(NSEvent.removeMonitor)
        keyMonitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === window, handles(event) else { return event }
            return nil
        }
    }

    /// The keys that work whatever has the keyboard: a document or a player would keep them.
    func handles(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // With ⌘ they work in a page too, and never on the text of the conversation under it.
        if modifiers.subtracting(.shift) == .command, zoom(event.charactersIgnoringModifiers) { return true }
        // What is typed into a page is the page's, except the way out.
        if (stage as? WebPageView)?.isFocused == true, event.keyCode != 53 { return false }
        if modifiers.subtracting(.shift).isEmpty, zoom(event.charactersIgnoringModifiers) { return true }
        guard modifiers.isEmpty else { return false }
        switch event.keyCode {
        case 53 where trimmingFrom != nil: cancelTrim()
        case 53 where area != nil: endArea()
        case 53: onDismiss()
        // With the keyboard on the control, they choose a view.
        case 123 where comparison != nil, 124 where comparison != nil:
            if window?.firstResponder === layoutControl { return false }
            stopAutoPlay()
            if comparison?.spec.isPair == true {
                comparison?.flip(toFirst: event.keyCode == 123)
            } else {
                comparison?.step(event.keyCode == 123 ? -1 : 1)
            }
        // In a clip the arrows step through its frames.
        case 123 where !(stage is AVPlayerView):
            stopAutoPlay()
            step(-1)
        case 124 where !(stage is AVPlayerView):
            stopAutoPlay()
            step(1)
        case 115 where !(stage is AVPlayerView): // Home
            if let comparison, !comparison.spec.isPair {
                stopAutoPlay()
                comparison.selectSlide(0)
            } else if comparison == nil, clips == nil, files.count > 1 {
                stopAutoPlay()
                jump(to: 0)
            } else {
                return false
            }
        case 119 where !(stage is AVPlayerView): // End
            if let comparison, !comparison.spec.isPair {
                stopAutoPlay()
                comparison.selectSlide(comparison.spec.sides.count - 1)
            } else if comparison == nil, clips == nil, files.count > 1 {
                stopAutoPlay()
                jump(to: files.count - 1)
            } else {
                return false
            }
        default:
            if !(stage is AVPlayerView), let ch = event.charactersIgnoringModifiers, ch.count == 1,
               let digit = Int(ch), digit >= 1, digit <= 9 {
                let target = digit - 1
                if let comparison, !comparison.spec.isPair, comparison.spec.sides.indices.contains(target) {
                    stopAutoPlay()
                    comparison.selectSlide(target)
                    return true
                }
                if comparison == nil, clips == nil, files.count > 1, files.indices.contains(target) {
                    stopAutoPlay()
                    jump(to: target)
                    return true
                }
            }
            return false
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if handles(event) { return }
        switch event.charactersIgnoringModifiers {
        case " ": onDismiss()
        case "\t": window?.selectNextKeyView(nil)
        case "\u{19}": window?.selectPreviousKeyView(nil)
        // Nothing under the scrim should hear the rest.
        default: break
        }
    }

    /// Whether `key` zooms or sizes what is showing.
    private func zoom(_ key: String?) -> Bool {
        let picture = stage as? ZoomView ?? comparison?.zooms.first, document = stage as? PDFView
        guard picture != nil || document != nil else {
            guard canResize else { return false }
            switch key {
            case "+", "=": resize(to: shownScale * 1.2)
            case "-": resize(to: shownScale / 1.2)
            case "0": resize(to: 1)
            default: return false
            }
            return true
        }
        switch key {
        case "+", "=":
            picture?.zoom(by: 1.4)
            document?.zoomIn(nil)
        case "-":
            picture?.zoom(by: 1 / 1.4)
            document?.zoomOut(nil)
        case "0":
            picture?.fit()
            document?.autoScales = true
            if document != nil { resize(to: 1) }
        default: return false
        }
        return true
    }

    // MARK: Actions

    /// The moment on screen, for a clip.
    private var time: CMTime? { MarkdownImage.Kind(file).plays ? player?.currentTime() : nil }

    private func askAbout() {
        if let comparison { return ComparisonView.quote(comparison.spec).map(finish(asking:)) ?? () }
        if let clips { return ComparisonView.quote(clips, at: time).map(finish(asking:)) ?? () }
        guard let quote = selectedText.flatMap({ quoted($0) }) ?? MediaActions.quote(file, at: time) else { return }
        finish(asking: quote)
    }

    /// Text the reader selected in a document or a picture.
    private var selectedText: String? {
        let words = (stage as? PDFView)?.currentSelection?.string ?? text?.selected
        return words.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 }
    }

    private func quoted(_ words: String) -> ComposerQuote? {
        let page = (stage as? PDFView).flatMap { view in
            view.currentSelection?.pages.first.flatMap { view.document?.index(for: $0) }
        }
        let place = page.map { ", page \($0 + 1)" } ?? ""
        return ComposerQuote(text: "\(words)\n(from \(file.lastPathComponent)\(place): \(file.path))", origin: .reply)
    }

    // MARK: Asking about an area

    func toggleArea() {
        if area == nil { beginArea() } else { endArea() }
    }

    @discardableResult private func beginArea() -> AreaSelector? {
        guard ask != nil, let stage, trimmingFrom == nil, picture != nil || stage is AVPlayerView else { return nil }
        stopAutoPlay()
        // The box is on one frame.
        player?.pause()
        let selector = AreaSelector()
        selector.onCancel = { [weak self] in self?.endArea() }
        selector.onAsk = { [weak self] in self?.ask(aboutArea: $0) }
        addSubview(selector, positioned: .below, relativeTo: header)
        area = selector
        areaButton.contentTintColor = .controlAccentColor
        resizer.isHidden = true
        needsLayout = true
        layoutSubtreeIfNeeded()
        window?.invalidateCursorRects(for: selector)
        return selector
    }

    private func endArea() {
        area?.removeFromSuperview()
        area = nil
        areaButton.contentTintColor = .white
        needsLayout = true
    }

    /// A drag across a picture that shows whole has nothing to pan, so it draws a box.
    private func dragArea(_ event: NSEvent, from start: NSPoint) {
        if event.type == .leftMouseUp { return area?.end() ?? () }
        if area == nil { beginArea()?.begin(at: convert(start, from: nil)) }
        area?.extend(to: convert(event.locationInWindow, from: nil))
    }

    /// Where the picture itself is, without the room around it.
    private func showing(in stage: NSView) -> CGRect {
        guard let zoom = stage as? ZoomView else {
            return (stage as? AVPlayerView).map { convert($0.videoBounds, from: $0) } ?? stage.frame
        }
        return convert(zoom.pictureBounds, from: zoom.pictureView).intersection(stage.frame)
    }

    private func ask(aboutArea box: CGRect) {
        guard let stage else { return }
        let whole = (stage as? ZoomView).map { convert($0.pictureBounds, from: $0.pictureView) } ?? showing(in: stage)
        guard whole.width > 0, whole.height > 0 else { return }
        let unit = CGRect(
            x: (box.minX - whole.minX) / whole.width, y: (box.minY - whole.minY) / whole.height,
            width: box.width / whole.width, height: box.height / whole.height)
        let picture = picture, time = time
        read { file -> ComposerQuote? in
            guard let image = picture?.image ?? time.flatMap({ MarkdownImage.frame(of: file, at: $0, maxPixels: 8192) })
            else { return nil }
            let pixels = MediaArea.pixels(unit, of: image)
            return MediaArea.save(pixels, of: image, backing: picture?.backing?.cgColor).flatMap {
                MediaArea.quote(
                    pixels, of: CGSize(width: image.width, height: image.height), in: file, at: time?.seconds, saved: $0)
            }
        } then: { viewer, quote in
            guard let quote else {
                viewer.showDetail("Couldn’t copy that area")
                return viewer.endArea()
            }
            viewer.finish(asking: quote)
        }
    }

    private func finish(asking quote: ComposerQuote) {
        // First, because closing gives the keyboard back to where it was.
        onDismiss()
        ask?(quote)
    }

    func viewSource() {
        let file = file
        onDismiss()
        if let showSource { return showSource(file) }
        if !ExternalEditor.open(fileURL: file) { NSSound.beep() }
    }

    private func showMenu() {
        let menu = NSMenu()
        MediaActions.addItems(for: file, at: time, to: menu, from: moreButton)
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: moreButton.bounds.maxY + 4), in: moreButton)
    }

    /// The system's trimming handles; Trim then asks where to save, and the clip itself is
    /// never written to.
    func trim() {
        guard trimmer == nil, let bar, let player, let item = player.currentItem else { return }
        let view = AVPlayerView(frame: bar.frame)
        // AVKit only trims with controls of its own.
        view.controlsStyle = .inline
        view.player = player
        guard view.canBeginTrimming else { return view.player = nil }
        stopAutoPlay()
        endArea()
        player.pause()
        // Its own small picture would show around the handles.
        let cover = NSBox(frame: view.bounds)
        cover.boxType = .custom
        cover.borderWidth = 0
        cover.fillColor = .black
        cover.autoresizingMask = [.width, .height]
        view.contentOverlayView?.addSubview(cover)
        view.wantsLayer = true
        view.layer?.cornerRadius = 8
        view.layer?.masksToBounds = true
        addSubview(view, positioned: .below, relativeTo: header)
        bar.isHidden = true
        trimmer = view
        needsLayout = true
        layoutSubtreeIfNeeded()
        let time = item.currentTime()
        trimmingFrom = time
        view.beginTrimming { [weak self] result in
            // Nil when Escape has already put the clip back.
            guard let self, trimmingFrom != nil else { return }
            trimmingFrom = nil
            let start = item.reversePlaybackEndTime.isNumeric ? item.reversePlaybackEndTime : .zero
            let end = item.forwardPlaybackEndTime.isNumeric ? item.forwardPlaybackEndTime : item.duration
            removeTrimmer()
            // Only the copy is cut short, not the clip on screen.
            restore(item, to: time)
            guard result == .okButton else { return }
            save(CMTimeRange(start: start, end: end), of: file)
        }
    }

    private func removeTrimmer() {
        guard let trimmer else { return }
        let hadKeyboard = (window?.firstResponder as? NSView)?.isDescendant(of: trimmer) == true
        trimmer.player = nil
        trimmer.removeFromSuperview()
        self.trimmer = nil
        bar?.isHidden = false
        if hadKeyboard { window?.makeFirstResponder(focusTarget) }
        needsLayout = true
    }

    /// AVKit has a Cancel button but no way to press it, and ignores Escape: show the clip afresh.
    private func cancelTrim() {
        guard let player, let trimmingFrom else { return }
        player.currentItem.map { restore($0, to: trimmingFrom) }
        borrowed = player
        let kept = scale
        load()
        scale = kept
    }

    private func restore(_ item: AVPlayerItem, to time: CMTime) {
        item.reversePlaybackEndTime = .invalid
        item.forwardPlaybackEndTime = .invalid
        item.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: nil)
    }

    private func save(_ range: CMTimeRange, of file: URL) {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.directoryURL = file.deletingLastPathComponent()
        panel.nameFieldStringValue = file.deletingPathExtension().lastPathComponent + "-trimmed." + file.pathExtension
        // Not weakly: closing the view while it saves must not lose the copy, or the error.
        panel.beginSheetModal(for: window) { [self] response in
            guard response == .OK, let copy = panel.url else { return }
            showDetail("Saving…")
            Task { @MainActor in
                do {
                    try await MediaTrim.save(range, of: file, to: copy)
                    trimmed(file, to: range, savedAt: copy)
                } catch {
                    if self.file == file, stage != nil { describe() }
                    let alert = NSAlert(error: error)
                    alert.messageText = "Couldn’t save the trimmed clip"
                    await alert.beginSheetModal(for: window)
                }
            }
        }
    }

    private func trimmed(_ file: URL, to range: CMTimeRange, savedAt copy: URL) {
        let from = MarkdownImage.timestamp(range.start.seconds, exact: true)
        let to = MarkdownImage.timestamp(range.end.seconds, exact: true)
        let quote = ComposerQuote(
            text: "\(copy.lastPathComponent) is \(file.lastPathComponent) from \(from) to \(to) (\(copy.path))",
            origin: .reply)
        let isShowing = self.file == file && stage != nil
        if let ask, let quote {
            // The reader may have moved on to another file while it saved.
            if isShowing { finish(asking: quote) } else { ask(quote) }
        } else {
            if isShowing { describe() }
            NSWorkspace.shared.activateFileViewerSelecting([copy])
        }
    }
}

enum MediaTrim {
    enum Failure: LocalizedError {
        case unreadable, original

        var errorDescription: String? {
            switch self {
            case .unreadable: "The clip can’t be exported without converting it."
            case .original: "That is the clip itself. Save the shorter copy under another name."
            }
        }
    }

    /// Copy `range` of `file` to `destination` without encoding it again. Written beside it
    /// first: the destination may be a file that exists, though never the clip itself.
    static func save(_ range: CMTimeRange, of file: URL, to destination: URL) async throws {
        // By identity, not by path: names differ in case, and a file can have two of them.
        func identity(_ url: URL) -> NSObjectProtocol? {
            try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        }
        if let original = identity(file), original.isEqual(identity(destination)) { throw Failure.original }
        guard let asset = MarkdownImage.player(file),
              let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough)
        else { throw Failure.unreadable }
        let type: AVFileType = switch destination.pathExtension.lowercased() {
        case "mp4": .mp4
        case "m4v": .m4v
        default: .mov
        }
        guard export.supportedFileTypes.contains(type) else { throw Failure.unreadable }
        let files = FileManager.default
        let folder = try files.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? files.removeItem(at: folder) }
        let made = folder.appendingPathComponent(destination.lastPathComponent)
        export.timeRange = range
        try await export.export(to: made, as: type)
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: made)
        } else {
            try files.moveItem(at: made, to: destination)
        }
    }
}

/// A picture that fits its room until it is pinched, double-clicked or scrolled with ⌘ held.
final class ZoomView: NSScrollView {
    private let picture = PictureView()
    /// A drag while the whole picture shows, with where in the window it began; the last event
    /// is the button coming up.
    var onFittedDrag: ((NSEvent, NSPoint) -> Void)?
    private var fittedDragStart: NSPoint?
    private var isDragging = false

    var pictureView: NSView { documentView ?? picture }
    var pictureBounds: CGRect { pictureView.bounds }
    func add(_ text: PictureText) { picture.add(text) }

    init() {
        super.init(frame: .zero)
        let clip = CenteringClipView()
        clip.drawsBackground = false
        contentView = clip
        drawsBackground = false
        documentView = picture
        allowsMagnification = true
        hasHorizontalScroller = true
        hasVerticalScroller = true
        scrollerStyle = .overlay
        maxMagnification = 16
        minMagnification = 0.01
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    fileprivate func show(_ image: CGImage, size: CGSize, frames: Data?, backing: NSColor?) {
        picture.setFrameSize(size)
        picture.show(image, frames: frames, backing: backing)
        fit()
    }

    /// The document is a comparison: a drag moves its divider.
    private var comparison: ComparisonCanvas?

    /// `divides` when a drag moves the canvas's line, rather than panning.
    func show(_ canvas: ComparisonCanvas, size: CGSize, divides: Bool) {
        canvas.setFrameSize(size)
        documentView = canvas
        comparison = divides ? canvas : nil
        fit()
    }

    /// The other pictures of a group, which zoom and pan with this one.
    private final class WeakZoom { weak var value: ZoomView?; init(_ value: ZoomView) { self.value = value } }
    private var partners: [WeakZoom] = []
    private var isFollowing = false
    /// The document moved or changed size on screen.
    var onMove: () -> Void = {}

    func pair(with other: ZoomView) {
        Self.pairAll([self, other])
    }

    static func pairAll(_ zooms: [ZoomView]) {
        for zoom in zooms {
            zoom.partners = zooms.filter { $0 !== zoom }.map(WeakZoom.init)
        }
    }

    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        if clip === contentView { moved() }
    }

    private func moved() {
        let clip = contentView
        if !isFollowing {
            for ref in partners {
                guard let partner = ref.value, !partner.isFollowing else { continue }
                partner.isFollowing = true
                if partner.magnification != magnification { partner.magnification = magnification }
                partner.contentView.scroll(to: clip.bounds.origin)
                partner.reflectScrolledClipView(partner.contentView)
                partner.isFollowing = false
            }
        }
        onMove()
    }

    override var magnification: CGFloat {
        didSet { comparison?.magnification = magnification }
    }

    /// How big it shows, where 1 is whole and as large as there is room for.
    var scale: CGFloat { magnification / fitting }

    /// The least it can be made: a quarter of whole, unless that is too small to see.
    private var least: CGFloat { min(fitting, max(fitting / 4, 120 / max(1, pictureView.frame.width))) }

    private var fitting: CGFloat {
        let size = pictureView.frame.size
        guard size.width > 0, bounds.width > 0, bounds.height > 0 else { return 1 }
        return MarkdownImage.enlarged(size, in: bounds.size).width / size.width
    }

    /// Whether it still shows whole, so a resized window should refit it.
    private var isFitted = true {
        didSet {
            guard isFitted != oldValue else { return }
            for ref in partners { ref.value?.isFitted = isFitted }
        }
    }

    func fit() {
        magnification = fitting
        isFitted = true
    }

    /// The magnification and the middle of what shows, when it isn't the whole picture.
    var zoomedPlace: (magnification: CGFloat, center: CGPoint)? {
        let shown = contentView.bounds
        return isFitted ? nil : (magnification, CGPoint(x: shown.midX, y: shown.midY))
    }

    func show(_ place: (magnification: CGFloat, center: CGPoint)) {
        magnification = place.magnification
        isFitted = false
        let size = contentView.bounds.size
        contentView.scroll(to: contentView.constrainBoundsRect(CGRect(
            x: place.center.x - size.width / 2, y: place.center.y - size.height / 2,
            width: size.width, height: size.height)).origin)
        reflectScrolledClipView(contentView)
    }

    func zoom(by factor: CGFloat, at point: CGPoint? = nil) {
        let wanted = min(maxMagnification, max(least, magnification * factor))
        let center = point ?? CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        setMagnification(wanted, centeredAt: center)
        comparison?.magnification = wanted
        isFitted = abs(wanted - fitting) < 0.001
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if isFitted { fit() }
    }

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        comparison?.magnification = magnification
        isFitted = false
        moved()
        guard event.phase == .ended else { return }
        // Close to whole means whole.
        if abs(scale - 1) < 0.04 { fit() } else if magnification < least { zoom(by: least / magnification) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else { return super.scrollWheel(with: event) }
        zoom(by: 1 + event.scrollingDeltaY / 100, at: pictureView.convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        let point = pictureView.convert(event.locationInWindow, from: nil)
        guard pictureBounds.contains(point) else { return superview?.mouseDown(with: event) ?? () }
        // With all of it showing there is nothing to pan.
        fittedDragStart = scale < 1.001 && event.clickCount == 1 ? event.locationInWindow : nil
        guard event.clickCount == 2 else { return }
        if isFitted { zoom(by: 2.5, at: point) } else { fit() }
    }

    override func mouseDragged(with event: NSEvent) {
        if let comparison {
            let x = comparison.convert(event.locationInWindow, from: nil).x
            comparison.split = x / max(1, comparison.bounds.width)
            return
        }
        if let start = fittedDragStart, let onFittedDrag {
            let moved = hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y)
            guard isDragging || moved > 4 else { return }
            isDragging = true
            return onFittedDrag(event, start)
        }
        guard !isFitted else { return }
        let origin = contentView.bounds.origin
        contentView.scroll(to: contentView.constrainBoundsRect(CGRect(
            x: origin.x - event.deltaX / magnification, y: origin.y - event.deltaY / magnification,
            width: contentView.bounds.width, height: contentView.bounds.height)).origin)
        reflectScrolledClipView(contentView)
    }

    override func mouseUp(with event: NSEvent) {
        if isDragging, let start = fittedDragStart { onFittedDrag?(event, start) }
        isDragging = false
        fittedDragStart = nil
    }
}

/// A comparison large: in one frame (slider for pairs, slideshow for 3+), or side by side /
/// stacked and zoomed and panned together.
final class ComparisonStage: NSView {
    let spec: ComparisonSpec
    let sizes: [CGSize?]
    private(set) var arrangement: ComparisonLayout
    private(set) var activeIndex: Int
    private(set) var zooms: [ZoomView] = []
    private(set) var labels: [NSTextField]
    var onArrange: () -> Void = {}
    var onSlideChange: () -> Void = {}
    /// The line between two pictures moved.
    var onFlip: () -> Void = {}
    /// Which of the sides are on screen at all.
    var shownSides: [Bool] {
        switch arrangement {
        case .slider: sliderCanvas.map { [$0.split > 0, $0.split < 1] } ?? []
        case .slideshow: spec.sides.indices.map { $0 == activeIndex }
        case .sideBySide, .stacked: spec.sides.map { _ in true }
        }
    }
    var onPicturesLoaded: (([CGImage?]) -> Void)?
    private let choose: (ComparisonLayout) -> Void
    private let sliderCanvas: ComparisonCanvas?
    private let slideshowCanvas: ComparisonCanvas?
    private let paneCanvases: [ComparisonCanvas]
    private var allCanvases: [ComparisonCanvas] {
        [sliderCanvas, slideshowCanvas].compactMap { $0 } + paneCanvases
    }

    private static let gap: CGFloat = 12

    init(
        _ spec: ComparisonSpec, sizes: [CGSize?], layout: ComparisonLayout, initialIndex: Int = 0,
        choose: @escaping (ComparisonLayout) -> Void
    ) {
        self.spec = spec
        self.sizes = sizes
        self.choose = choose
        let available = ComparisonLayout.available(for: spec.sides.count)
        let resolved = available.contains(layout) ? layout : (spec.isPair ? .slider : .slideshow)
        arrangement = resolved
        let clamped = min(max(0, initialIndex), max(0, spec.sides.count - 1))
        activeIndex = clamped
        if spec.isPair {
            let slider = ComparisonCanvas(spec)
            slider.sizes = sizes
            slider.split = 0.5
            sliderCanvas = slider
            slideshowCanvas = nil
        } else {
            sliderCanvas = nil
            let slide = ComparisonCanvas(spec, sideIndex: clamped)
            slide.sizes = sizes
            slideshowCanvas = slide
        }
        paneCanvases = spec.sides.indices.map { index in
            let canvas = ComparisonCanvas(spec, sideIndex: index)
            canvas.sizes = sizes
            return canvas
        }
        labels = spec.sides.map { ComparisonView.pill($0.label) }
        super.init(frame: .zero)
        labels.forEach(addSubview)
        sliderCanvas?.onSplit = { [weak self] in
            self?.placeLabels()
            self?.onFlip()
        }
        ComparisonCanvas.load(allCanvases, maxPixels: 8192) { [weak self] pictures in
            self?.onPicturesLoaded?(pictures)
        }
        arrange(resolved)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// The reader's choice, which the answer keeps too.
    func pick(_ layout: ComparisonLayout) {
        let available = ComparisonLayout.available(for: spec.sides.count)
        let resolved = available.contains(layout) ? layout : (spec.isPair ? .slider : .slideshow)
        sliderCanvas?.split = 0.5
        if resolved != arrangement { arrange(resolved) }
        choose(resolved)
    }

    /// Show one picture whole, in the place of the other (pairs only). Only a way of looking:
    /// the answer keeps its layout.
    func flip(toFirst: Bool) {
        guard spec.isPair else { return }
        if arrangement != .slider { arrange(.slider) }
        sliderCanvas?.split = toFirst ? 1 : 0
    }

    /// Step through slides in a 3+ comparison, keeping zoom/pan steady.
    func step(_ delta: Int) {
        guard !spec.isPair, !spec.sides.isEmpty else { return }
        let target = (activeIndex + delta + spec.sides.count) % spec.sides.count
        selectSlide(target)
    }

    /// Jump to a specific slide in a 3+ comparison.
    func selectSlide(_ index: Int) {
        guard !spec.isPair, spec.sides.indices.contains(index) else { return }
        activeIndex = index
        if arrangement != .slideshow {
            slideshowCanvas?.setSideIndex(index, animated: false)
            arrange(.slideshow)
        } else {
            slideshowCanvas?.setSideIndex(index, animated: true)
            placeLabels()
            onSlideChange()
        }
    }

    private func arrange(_ layout: ComparisonLayout) {
        arrangement = layout
        // Someone zoomed in on a detail is still looking at it.
        let place = zooms.first?.zoomedPlace
        zooms.forEach { $0.removeFromSuperview() }
        let shown: [ComparisonCanvas]
        switch layout {
        case .slider:
            shown = [sliderCanvas ?? paneCanvases[0]]
        case .slideshow:
            slideshowCanvas?.setSideIndex(activeIndex, animated: false)
            shown = [slideshowCanvas ?? paneCanvases[activeIndex]]
        case .sideBySide, .stacked:
            shown = paneCanvases
        }
        zooms = shown.map { canvas in
            let zoom = ZoomView()
            zoom.show(canvas, size: ComparisonView.whole(sizes), divides: layout == .slider)
            zoom.onMove = { [weak self] in self?.placeLabels() }
            addSubview(zoom, positioned: .below, relativeTo: labels[0])
            return zoom
        }
        if zooms.count >= 2 { ZoomView.pairAll(zooms) }
        needsLayout = true
        if let place {
            layoutSubtreeIfNeeded()
            zooms[0].show(place)
        }
        onArrange()
    }

    override func layout() {
        super.layout()
        if arrangement == .stacked, zooms.count >= 2 {
            let count = CGFloat(zooms.count)
            let height = max(1, (bounds.height - Self.gap * (count - 1)) / count)
            for (index, zoom) in zooms.enumerated() {
                zoom.frame = CGRect(x: 0, y: CGFloat(index) * (height + Self.gap), width: bounds.width, height: height)
            }
        } else {
            let count = CGFloat(max(1, zooms.count))
            let width = max(1, (bounds.width - Self.gap * (count - 1)) / count)
            for (index, zoom) in zooms.enumerated() {
                zoom.frame = CGRect(x: CGFloat(index) * (width + Self.gap), y: 0, width: width, height: bounds.height)
            }
        }
        placeLabels()
    }

    private func placeLabels() {
        let panes = zooms.map { convert($0.pictureBounds, from: $0.pictureView).intersection($0.frame) }
        // Until panes have been laid out.
        guard !panes.contains(where: \.isNull) else { return }
        switch arrangement {
        case .slider:
            if let pane = panes.first, let sliderCanvas {
                ComparisonView.place(labels, in: pane, split: sliderCanvas.split)
            }
        case .slideshow:
            if let pane = panes.first {
                for (index, label) in labels.enumerated() {
                    if index == activeIndex {
                        ComparisonView.place([label], in: [pane])
                    } else {
                        label.isHidden = true
                    }
                }
            }
        case .sideBySide, .stacked:
            ComparisonView.place(labels, in: panes)
        }
    }

    // A click beside the pictures closes the large view.
    override func mouseDown(with event: NSEvent) { superview?.mouseDown(with: event) }
}
