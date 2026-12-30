import AppKit
import AVKit

/// A comparison's two clips as one: next to each other in a single picture, played by a single
/// player. Two players would drift apart, and at a tenth of the speed that is easy to see.
struct ClipPair {
    let asset: AVAsset
    let layout: AVVideoComposition

    /// A step from frame to frame, whatever rate the clips were recorded at.
    private static let step = CMTime(value: 1, timescale: 60)
    /// More than any screen shows; past it, playing smoothly matters more.
    private static let maxWidth: CGFloat = 4096

    /// Between the clips, as a share of one's width: it scales with them.
    private static func gap(_ side: CGSize) -> CGFloat { max(2, (side.width * 0.02).rounded()) }

    /// Room for all clips at one scale, from their sizes.
    static func size(_ sizes: [CGSize?]) -> CGSize {
        let count = max(2, sizes.count)
        let side = ComparisonView.whole(sizes)
        return CGSize(width: side.width * CGFloat(count) + gap(side) * CGFloat(count - 1), height: side.height)
    }

    /// Where each clip goes in a picture `bounds` big.
    static func panes(in bounds: CGRect, sizes: [CGSize?]) -> [CGRect] {
        let count = max(2, sizes.count)
        let side = ComparisonView.whole(sizes), total = size(sizes)
        let scale = bounds.width / max(1, total.width)
        let width = side.width * scale
        let spacing = gap(side) * scale
        return (0..<count).map { index in
            CGRect(x: bounds.minX + CGFloat(index) * (width + spacing), y: bounds.minY, width: width, height: bounds.height)
        }
    }

    private struct Source {
        let asset: AVURLAsset
        let track: AVAssetTrack
        /// Upright, with its top left corner at zero.
        let upright: CGAffineTransform
        let size: CGSize
        /// Its picture, which can start a moment into the file.
        let range: CMTimeRange

        init?(_ file: URL) {
            guard let asset = MarkdownImage.player(file), let track = asset.tracks(withMediaType: .video).first else { return nil }
            let box = CGRect(origin: .zero, size: track.naturalSize).applying(track.preferredTransform)
            let start = track.segments.first { !$0.isEmpty }?.timeMapping.target.start ?? track.timeRange.start
            let range = CMTimeRange(start: start, end: track.timeRange.end)
            guard box.width > 0, box.height > 0, range.duration > .zero else { return nil }
            self.asset = asset
            self.track = track
            self.range = range
            size = box.size
            upright = track.preferredTransform.concatenating(CGAffineTransform(translationX: -box.minX, y: -box.minY))
        }
    }

    /// Nil when neither file has a picture to play. One that is gone leaves its half empty.
    init?(_ files: [URL]) {
        let sources = files.map(Source.init)
        guard let length = sources.compactMap({ $0?.range.end }).max() else { return nil }
        // Like the files themselves (`MarkdownImage.player`), never reads anything they point at.
        let both = AVMutableComposition(urlAssetInitializationOptions: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
        ])
        let sizes = sources.map { $0?.size }, whole = Self.size(sizes)
        let scale = min(1, Self.maxWidth / whole.width)
        var placed: [AVVideoCompositionLayerInstruction] = []
        for (source, pane) in zip(sources, Self.panes(in: CGRect(origin: .zero, size: whole), sizes: sizes)) {
            guard let source, let line = both.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            guard Self.fill(line, with: source, upTo: length) else {
                both.removeTrack(line)
                continue
            }
            let place = AVMutableVideoCompositionLayerInstruction(assetTrack: line)
            place.setTransform(
                source.upright.concatenating(CGAffineTransform(translationX: pane.minX, y: pane.minY))
                    .concatenating(CGAffineTransform(scaleX: scale, y: scale)), at: .zero)
            placed.append(place)
        }
        guard !placed.isEmpty else { return nil }
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: both.duration)
        // In RGB: a gray in its own color space comes out black.
        instruction.backgroundColor = NSColor(srgbRed: 0.35, green: 0.35, blue: 0.35, alpha: 1).cgColor
        instruction.layerInstructions = placed
        let layout = AVMutableVideoComposition()
        layout.renderSize = CGSize(width: (whole.width * scale).rounded(), height: (whole.height * scale).rounded())
        layout.frameDuration = Self.step
        layout.instructions = [instruction]
        asset = both
        self.layout = layout
    }

    /// The clip at its own times, standing still on its first frame before and its last after,
    /// so the two run together and neither goes blank.
    private static func fill(_ line: AVMutableCompositionTrack, with source: Source, upTo length: CMTime) -> Bool {
        let moment = CMTime(value: 1, timescale: 600), range = source.range
        func hold(_ start: CMTime, from place: CMTime, until end: CMTime) throws {
            guard end - place > moment else { return }
            try line.insertTimeRange(CMTimeRange(start: start, duration: moment), of: source.track, at: place)
            line.scaleTimeRange(CMTimeRange(start: place, duration: moment), toDuration: end - place)
        }
        do {
            try hold(range.start, from: .zero, until: range.start)
            try line.insertTimeRange(range, of: source.track, at: line.timeRange.end.isNumeric ? line.timeRange.end : .zero)
            try hold(max(range.start, range.end - moment), from: line.timeRange.end, until: length)
            return true
        } catch {
            return false
        }
    }

    /// Exactly the picture the player starts with, so nothing moves when it takes over.
    func still(maxPixels: Int) -> CGImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = layout
        generator.maximumSize = CGSize(width: maxPixels, height: maxPixels)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try? generator.copyCGImage(at: .zero, actualTime: nil)
    }

    func item() -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset)
        item.videoComposition = layout
        return item
    }
}

/// Two clips in an answer: a still until the reader plays them, with their controls underneath.
final class ClipComparisonView: NSView, FigureContent {
    private static let reader = DispatchQueue(label: "pcode.clip-comparisons", qos: .userInitiated)

    let spec: ComparisonSpec
    var ask: ((ComposerQuote) -> Void)?
    var sizes: [CGSize?] { didSet { names.sizes = sizes } }

    let bar = MediaPlayerBar()
    private let picture = CALayer()
    private let playMark = NSImageView()
    private let names: ClipNames
    private let problem = NSTextField(labelWithString: "These videos can’t be played")
    private var playerView: AnswerPlayerView?
    private var hasLoaded = false
    private var isPressed = false

    var player: MediaPlayer? { playerView?.player as? MediaPlayer }

    static func fitted(_ sizes: [CGSize?], width: CGFloat) -> CGSize {
        let whole = ClipPair.size(sizes)
        let scale = min(1, width / whole.width, ComparisonView.maxHeight / whole.height)
        return CGSize(
            width: max(1, (whole.width * scale).rounded()),
            height: max(1, (whole.height * scale).rounded()) + MediaPlayerBar.height)
    }

    init(_ spec: ComparisonSpec) {
        self.spec = spec
        sizes = Array(repeating: nil, count: spec.sides.count)
        names = ClipNames(spec)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.addSublayer(picture)
        playMark.image = NSImage(systemSymbolName: "play.circle.fill", accessibilityDescription: nil)
        playMark.symbolConfiguration = .init(pointSize: 44, weight: .regular)
            .applying(.init(paletteColors: [.white, .black.withAlphaComponent(0.55)]))
        bar.isExact = true
        bar.onPlay = { [weak self] in self?.play() }
        problem.textColor = .secondaryLabelColor
        problem.alignment = .center
        problem.isHidden = true
        // Its header has the names otherwise.
        names.isHidden = spec.isDescribed
        for view in [problem, playMark, names, bar] { addSubview(view) }
        toolTip = spec.isPair ? "Click to open and play both" : "Click to open and play all"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Compare \(spec.spoken)")
        // Pressing it opens the large view, and outside a transcript no row speaks for it.
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Play in answer") { [weak self] in
            self?.play()
            return self != nil
        }])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = NSColor.quaternarySystemFill.cgColor }

    /// The play mark only sits on the picture.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === playMark || hit === problem ? self : hit
    }

    override func layout() {
        super.layout()
        let place = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - MediaPlayerBar.height))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.frame = place
        CATransaction.commit()
        playerView?.frame = place
        playMark.frame = CGRect(x: place.midX - 28, y: place.midY - 28, width: 56, height: 56)
        playMark.isHidden = playerView != nil || !hasPicture
        bar.frame = CGRect(x: 0, y: place.maxY, width: bounds.width, height: MediaPlayerBar.height)
        names.frame = place
        problem.frame = CGRect(x: 0, y: place.midY - 9, width: place.width, height: 18)
    }

    private var hasPicture: Bool { picture.contents != nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !hasLoaded else { return }
        hasLoaded = true
        Self.reader.async { [weak self, files = spec.files] in
            guard self != nil else { return }
            let pair = ClipPair(files), still = pair?.still(maxPixels: 2400)
            let length = pair.map { MarkdownImage.timestamp($0.asset.duration.seconds, exact: true) }
            DispatchQueue.main.async { self?.show(still, length: length) }
        }
    }

    /// Without a `length` there is nothing to play, until the row is next on screen.
    private func show(_ still: CGImage?, length: String?) {
        hasLoaded = length != nil
        problem.isHidden = hasLoaded
        bar.isHidden = !hasLoaded
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.contents = still
        CATransaction.commit()
        bar.length = length ?? ""
        needsLayout = true
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        // Scrolled away, or its session closed: never keep playing unseen.
        if newWindow == nil { detachPlayer()?.leave() }
    }

    // MARK: Playing

    func play() {
        if let player { return player.rate == 0 ? player.resume() : player.pause() }
        guard let player = MediaPlayer(comparing: spec.files) else { return }
        let view = AnswerPlayerView(frame: picture.frame)
        view.controlsStyle = .none
        view.player = player
        bar.player = player
        // Under the names, which stay on the picture.
        addSubview(view, positioned: .below, relativeTo: playMark)
        playerView = view
        // They may only have turned up since the row looked for them.
        problem.isHidden = true
        bar.isHidden = false
        toolTip = nil
        needsLayout = true
        player.play()
    }

    private func detachPlayer() -> MediaPlayer? {
        let player = player
        bar.player = nil
        playerView?.player = nil
        playerView?.removeFromSuperview()
        playerView = nil
        needsLayout = true
        return player
    }

    func openLarge() {
        // Handed over, not shared: this row may scroll away while the large view plays.
        WorkspacePreview.showClips(spec, sizes: sizes, player: detachPlayer(), ask: ask, from: self)
    }

    override func mouseDown(with event: NSEvent) { isPressed = true }
    override func mouseUp(with event: NSEvent) {
        if isPressed, bounds.contains(convert(event.locationInWindow, from: nil)) { press() }
        isPressed = false
    }

    /// A click on the picture. Already playing here, it pauses.
    private func press() { player == nil ? openLarge() : play() }

    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }

    /// What the row offers VoiceOver, which sees the row and not the views in it.
    var namedActions: [(String, () -> Void)] {
        [
            (player.map { $0.rate != 0 } == true ? "Pause" : "Play", { [weak self] in self?.play() }),
            ("Open large view", { [weak self] in self?.openLarge() }),
        ]
    }

    override func menu(for event: NSEvent) -> NSMenu? { rowMenu }

    func figureMenu() -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(BlockMenuItem("Open Large View") { [weak self] in self?.openLarge() })
        menu.addItem(.separator())
        if let ask {
            let time = player?.currentTime()
            menu.addItem(BlockMenuItem(MediaActions.askTitle(at: time)) { [spec] in
                ComparisonView.quote(spec, at: time).map(ask)
            })
        }
        ComparisonView.addFileItems(for: spec, to: menu)
        return menu
    }
}

/// What each clip is called, over its corner. Clicks go to the picture under it.
final class ClipNames: NSView {
    let labels: [NSTextField]
    var sizes: [CGSize?] { didSet { if sizes != oldValue { needsLayout = true } } }

    init(_ spec: ComparisonSpec) {
        sizes = Array(repeating: nil, count: spec.sides.count)
        labels = spec.sides.map { ComparisonView.pill($0.label) }
        super.init(frame: .zero)
        labels.forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() {
        super.layout()
        ComparisonView.place(labels, in: ClipPair.panes(in: bounds, sizes: sizes))
    }
}

/// The two clips in the large view.
final class ClipComparisonStage: ClipPlayerView {
    init(_ spec: ComparisonSpec, sizes: [CGSize?]) {
        super.init(frame: .zero)
        controlsStyle = .none
        guard let over = contentOverlayView else { return }
        let names = ClipNames(spec)
        names.sizes = sizes
        names.frame = over.bounds
        names.autoresizingMask = [.width, .height]
        over.addSubview(names)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
