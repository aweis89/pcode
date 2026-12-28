import AppKit
import AVKit
import PDFKit
import QuickLookUI

/// The large view: one file from an answer over the dimmed conversation, with the answer's
/// others an arrow key away. A click outside it, or Escape, goes back to the text.
final class MediaViewer: NSView {
    private let files: [URL]
    private var index: Int
    /// Borrowed from a clip already playing in the answer, so it carries on where it was.
    private var borrowed: MediaPlayer?
    private let ask: ((ComposerQuote) -> Void)?
    /// Set by whoever put it on screen.
    var onDismiss: () -> Void = {}

    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let header = NSStackView()
    private lazy var askButton = MediaIconButton("text.bubble", "Add to Message") { [weak self] in self?.askAbout() }
    private(set) lazy var areaButton = MediaIconButton("rectangle.dashed", "Add part of this to message (drag a box)") { [weak self] in
        self?.toggleArea()
    }
    private lazy var trimButton = MediaIconButton("scissors", "Trim and save a copy") { [weak self] in self?.trim() }
    private lazy var moreButton = MediaIconButton("ellipsis", "More") { [weak self] in self?.showMenu() }
    private lazy var closeButton = MediaIconButton("xmark", "Close") { [weak self] in self?.onDismiss() }
    private lazy var previous = MediaIconButton("chevron.left", "Previous") { [weak self] in self?.step(-1) }
    private lazy var next = MediaIconButton("chevron.right", "Next") { [weak self] in self?.step(1) }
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
    /// Where the clip was when the trim began, which rewinds it; nil when not trimming.
    private var trimmingFrom: CMTime?
    private var keyMonitor: Any?

    private var file: URL { files[index] }
    var player: MediaPlayer? { (stage as? AVPlayerView)?.player as? MediaPlayer }
    /// What fills the middle, for tests.
    var shown: (file: URL, view: NSView?) { (file, stage) }

    init(
        files: [URL], index: Int, player: MediaPlayer?, ask: ((ComposerQuote) -> Void)?,
        comparison: ComparisonStage? = nil,
        clips: (spec: ComparisonSpec, sizes: [CGSize?], player: MediaPlayer)? = nil
    ) {
        self.files = files
        self.index = index
        borrowed = player
        self.ask = ask
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .white
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        detail.textColor = .white.withAlphaComponent(0.65)
        detail.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        header.orientation = .horizontal
        header.spacing = 8
        let gap = NSView()
        gap.setContentHuggingPriority(.init(1), for: .horizontal)
        layoutControl.isHidden = true
        for view in [title, detail, gap, layoutControl, askButton, areaButton, trimButton, moreButton, closeButton] {
            header.addArrangedSubview(view)
        }
        askButton.isHidden = ask == nil
        for view in [header, previous, next] { addSubview(view) }
        previous.isHidden = files.count < 2
        next.isHidden = files.count < 2
        // Tab goes round the buttons here, and VoiceOver stays off the covered conversation.
        let ring = [self, layoutControl, askButton, areaButton, trimButton, moreButton, closeButton, previous, next]
        for (view, following) in zip(ring, ring.dropFirst() + [self]) { view.nextKeyView = following }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityModal(true)
        if let comparison {
            load(comparison)
        } else if let clips {
            load(clips.spec, sizes: clips.sizes, player: clips.player)
        } else {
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

    /// What each side shows, over the two, when the answer says.
    private(set) var captions: [ComparisonCaption] = []
    private var captioned: ComparisonSpec?

    private func name(_ spec: ComparisonSpec) {
        title.stringValue = "\(spec.before.label) and \(spec.after.label)"
        if spec.isDescribed {
            captioned = spec
            captions = [spec.before, spec.after].map {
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
        let shapes = comparison.sizes.map { $0.map { "\(Int($0.width)) × \(Int($0.height))" } ?? "missing" }
        detail.stringValue = (shapes[0] == shapes[1] ? shapes[0] : "sizes differ: \(shapes[0]) and \(shapes[1])")
            + " · ← and → flip between them"
        layoutControl.isHidden = !ComparisonView.canChoose(comparison.sizes)
        layoutControl.appearance = NSAppearance(named: .darkAqua)
        comparison.onArrange = { [weak self, weak comparison] in
            guard let self, let comparison else { return }
            layoutControl.show(comparison.arrangement) { [weak comparison] in comparison?.pick($0) }
            needsLayout = true
        }
        comparison.onSplit = { [weak self, weak comparison] in
            // Flipped to one picture, only its header is about what is on screen.
            guard let self, let split = comparison?.shownSplit else { return }
            for (caption, isShown) in zip(captions, [split > 0, split < 1]) { caption.isHidden = !isShown }
        }
        comparison.onArrange()
        show(comparison)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// Stop whatever is playing or loaded.
    func close() {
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
        stage?.removeFromSuperview()
        stage = nil
    }

    // MARK: Showing a file

    private func load() {
        close()
        title.stringValue = file.lastPathComponent
        setAccessibilityLabel(file.lastPathComponent)
        toolTip = nil
        trimButton.isHidden = true
        areaButton.isHidden = true
        MediaPlayer.pauseOthers(than: borrowed)
        naturalSize = nil
        showDetail(nil)
        let kind = MarkdownImage.Kind(file)
        switch kind {
        case .image, .vector:
            let zoom = ZoomView()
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
        view.nextKeyView = comparison == nil ? askButton : layoutControl
        view.wantsLayer = true
        view.layer?.cornerRadius = 8
        view.layer?.masksToBounds = true
        addSubview(view, positioned: .below, relativeTo: header)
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
        let ring = [stage].compactMap { $0 } + made.controls + [askButton]
        for (view, following) in zip(ring, ring.dropFirst()) { view.nextKeyView = following }
    }

    /// A player steps frames with the arrow keys and pauses with Space.
    var focusTarget: NSView { stage is AVPlayerView || stage is PDFView ? stage ?? self : self }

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
                    ink: picture.flatMap(MarkdownImage.inkLightness), frames: MarkdownImage.animation(file))
        } then: { viewer, read in
            guard let size = read.size, let picture = read.picture else { return viewer.showQuickLook() }
            viewer.naturalSize = size
            let backing = MarkdownImageButton.backing(inkLightness: read.ink, isDark: true)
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
    }

    private func step(_ by: Int) {
        guard files.count > 1 else { return }
        index = (index + by + files.count) % files.count
        load()
    }

    // MARK: Layout and input

    override func layout() {
        super.layout()
        header.frame = CGRect(x: 16, y: 8, width: max(0, bounds.width - 32), height: 28)
        let side: CGFloat = files.count > 1 ? 48 : 20
        var area = CGRect(
            x: side, y: 44, width: max(1, bounds.width - side * 2), height: max(1, bounds.height - 64))
        placeCaptions(over: &area)
        previous.frame = CGRect(x: 12, y: area.midY - 14, width: 24, height: 28)
        next.frame = CGRect(x: bounds.width - 36, y: area.midY - 14, width: 24, height: 28)
        let stageFrame = stageFrame(in: area)
        stage?.frame = stageFrame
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
    }

    private static let controlsGap: CGFloat = 6
    private static let leastControlsWidth: CGFloat = 440
    private var controlsHeight: CGFloat { trimmer == nil ? MediaPlayerBar.height : 76 }

    private func stageFrame(in whole: CGRect) -> CGRect {
        let size: CGSize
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
        default: size = CGSize(width: min(1000, area.width), height: area.height)
        }
        return CGRect(
            x: (area.midX - size.width / 2).rounded(), y: (area.midY - size.height / 2).rounded(),
            width: size.width, height: size.height)
    }

    /// Each header over its half, which the pictures then start below.
    private func placeCaptions(over area: inout CGRect) {
        guard let captioned else { return }
        if comparison?.arrangement == .stacked {
            // In the order of the pictures below.
            var y = area.minY
            for (caption, side) in zip(captions, [captioned.before, captioned.after]) {
                let height = ComparisonCaption.height(side, width: area.width)
                caption.frame = CGRect(x: area.minX, y: y, width: area.width, height: height)
                y += height + 6
            }
            area.size.height = max(1, area.maxY - y - 4)
            area.origin.y = y + 4
            return
        }
        // Clips keep to the middle, and their headers with them.
        let across = clips == nil ? area.width : min(area.width, max(480, stageFrame(in: area).width))
        let gap: CGFloat = 24, width = max(1, (across - gap) / 2)
        let height = [captioned.before, captioned.after].map { ComparisonCaption.height($0, width: width) }.max() ?? 0
        for (index, caption) in captions.enumerated() {
            caption.frame = CGRect(
                x: area.midX - across / 2 + CGFloat(index) * (width + gap), y: area.minY, width: width, height: height)
        }
        area.size.height = max(1, area.height - height - 10)
        area.origin.y += height + 10
    }

    override func mouseDown(with event: NSEvent) {
        // Players and documents pass on clicks they don't use, and a missed trim handle is not
        // a click outside. A picture only passes on the ones beside it.
        let point = convert(event.locationInWindow, from: nil)
        if let stage, !(stage is ZoomView), !(stage is ComparisonStage), stage.frame.contains(point) { return }
        if trimmer?.frame.contains(point) == true { return }
        onDismiss()
    }
    override func cancelOperation(_ sender: Any?) { onDismiss() }
    override func scrollWheel(with event: NSEvent) {}

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyMonitor.map(NSEvent.removeMonitor)
        keyMonitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === window, handles(event) else { return event }
            return nil
        }
    }

    /// The keys that work whatever has the keyboard: a document or a player would keep them.
    func handles(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.subtracting(.shift).isEmpty, zoom(event.charactersIgnoringModifiers) { return true }
        guard modifiers.isEmpty else { return false }
        switch event.keyCode {
        case 53 where trimmingFrom != nil: cancelTrim()
        case 53 where area != nil: endArea()
        case 53: onDismiss()
        // With the keyboard on the control, they choose a view.
        case 123, 124 where comparison != nil:
            if window?.firstResponder === layoutControl { return false }
            comparison?.flip(toFirst: event.keyCode == 123)
        // In a clip the arrows step through its frames.
        case 123 where !(stage is AVPlayerView): step(-1)
        case 124 where !(stage is AVPlayerView): step(1)
        default: return false
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case " ": onDismiss()
        case "\t": window?.selectNextKeyView(nil)
        case "\u{19}": window?.selectPreviousKeyView(nil)
        // Nothing under the scrim should hear the rest.
        default: break
        }
    }

    /// Whether `key` zooms what is showing.
    private func zoom(_ key: String?) -> Bool {
        let picture = stage as? ZoomView ?? comparison?.zooms.first, document = stage as? PDFView
        guard picture != nil || document != nil else { return false }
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
        // The box is on one frame.
        player?.pause()
        let selector = AreaSelector()
        selector.onCancel = { [weak self] in self?.endArea() }
        selector.onAsk = { [weak self] in self?.ask(aboutArea: $0) }
        addSubview(selector, positioned: .below, relativeTo: header)
        area = selector
        areaButton.contentTintColor = .controlAccentColor
        needsLayout = true
        layoutSubtreeIfNeeded()
        window?.invalidateCursorRects(for: selector)
        return selector
    }

    private func endArea() {
        area?.removeFromSuperview()
        area = nil
        areaButton.contentTintColor = .white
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
        load()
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

    /// The other picture of a pair, which zooms and pans with this one.
    private weak var partner: ZoomView?
    private var isFollowing = false
    /// The document moved or changed size on screen.
    var onMove: () -> Void = {}

    func pair(with other: ZoomView) {
        partner = other
        other.partner = self
    }

    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        if clip === contentView { moved() }
    }

    private func moved() {
        let clip = contentView
        if let partner, !isFollowing {
            partner.isFollowing = true
            if partner.magnification != magnification { partner.magnification = magnification }
            partner.contentView.scroll(to: clip.bounds.origin)
            partner.reflectScrolledClipView(partner.contentView)
            partner.isFollowing = false
        }
        onMove()
    }

    override var magnification: CGFloat {
        didSet { comparison?.magnification = magnification }
    }

    private var fitting: CGFloat {
        let size = pictureView.frame.size
        guard size.width > 0, bounds.width > 0, bounds.height > 0 else { return 1 }
        return MarkdownImage.enlarged(size, in: bounds.size).width / size.width
    }

    /// Whether it still shows whole, so a resized window should refit it.
    private var isFitted = true {
        didSet { if isFitted != oldValue { partner?.isFitted = isFitted } }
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
        let wanted = min(maxMagnification, max(min(fitting, 1), magnification * factor))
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
        if event.phase == .ended, magnification <= fitting { fit() }
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else { return super.scrollWheel(with: event) }
        zoom(by: 1 + event.scrollingDeltaY / 100, at: pictureView.convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        let point = pictureView.convert(event.locationInWindow, from: nil)
        guard pictureBounds.contains(point) else { return superview?.mouseDown(with: event) ?? () }
        fittedDragStart = isFitted && event.clickCount == 1 ? event.locationInWindow : nil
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

/// A comparison large: in one frame, or next to each other and zoomed and panned together.
final class ComparisonStage: NSView {
    let spec: ComparisonSpec
    let sizes: [CGSize?]
    private(set) var arrangement: ComparisonLayout
    private(set) var zooms: [ZoomView] = []
    private(set) var labels: [NSTextField]
    var onArrange: () -> Void = {}
    var onSplit: () -> Void = {}
    /// Where the line is, or the middle when both pictures show whole.
    var shownSplit: CGFloat { arrangement == .slider ? canvases[0].split : 0.5 }
    private let choose: (ComparisonLayout) -> Void
    /// The slider, then one for each picture on its own.
    private let canvases: [ComparisonCanvas]

    private static let gap: CGFloat = 12

    init(
        _ spec: ComparisonSpec, sizes: [CGSize?], layout: ComparisonLayout,
        choose: @escaping (ComparisonLayout) -> Void
    ) {
        self.spec = spec
        self.sizes = sizes
        self.choose = choose
        arrangement = layout
        canvases = [0.5, 1, 0].map { split in
            let canvas = ComparisonCanvas(spec)
            canvas.sizes = sizes
            canvas.split = split
            return canvas
        }
        labels = [spec.before.label, spec.after.label].map(ComparisonView.pill)
        super.init(frame: .zero)
        labels.forEach(addSubview)
        canvases[0].onSplit = { [weak self] in
            self?.placeLabels()
            self?.onSplit()
        }
        ComparisonCanvas.load(canvases, maxPixels: 8192)
        arrange(layout)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// The reader's choice, which the answer keeps too.
    func pick(_ layout: ComparisonLayout) {
        canvases[0].split = 0.5
        if layout != arrangement { arrange(layout) }
        choose(layout)
    }

    /// Show one picture whole, in the place of the other. Only a way of looking: the answer
    /// keeps its layout.
    func flip(toFirst: Bool) {
        if arrangement != .slider { arrange(.slider) }
        canvases[0].split = toFirst ? 1 : 0
    }

    private func arrange(_ layout: ComparisonLayout) {
        arrangement = layout
        // Someone zoomed in on a detail is still looking at it.
        let place = zooms.first?.zoomedPlace
        zooms.forEach { $0.removeFromSuperview() }
        let shown = layout == .slider ? [canvases[0]] : Array(canvases.dropFirst())
        zooms = shown.map { canvas in
            let zoom = ZoomView()
            zoom.show(canvas, size: ComparisonView.whole(sizes), divides: layout == .slider)
            zoom.onMove = { [weak self] in self?.placeLabels() }
            addSubview(zoom, positioned: .below, relativeTo: labels[0])
            return zoom
        }
        if zooms.count == 2 { zooms[0].pair(with: zooms[1]) }
        needsLayout = true
        if let place {
            layoutSubtreeIfNeeded()
            zooms[0].show(place)
        }
        onArrange()
        onSplit()
    }

    override func layout() {
        super.layout()
        if arrangement == .stacked, zooms.count == 2 {
            let height = max(1, (bounds.height - Self.gap) / 2)
            for (index, zoom) in zooms.enumerated() {
                zoom.frame = CGRect(x: 0, y: CGFloat(index) * (height + Self.gap), width: bounds.width, height: height)
            }
        } else {
            let count = CGFloat(zooms.count)
            let width = max(1, (bounds.width - Self.gap * (count - 1)) / count)
            for (index, zoom) in zooms.enumerated() {
                zoom.frame = CGRect(x: CGFloat(index) * (width + Self.gap), y: 0, width: width, height: bounds.height)
            }
        }
        placeLabels()
    }

    private func placeLabels() {
        let panes = zooms.map { convert($0.pictureBounds, from: $0.pictureView).intersection($0.frame) }
        // Until both have been laid out.
        guard !panes.contains(where: \.isNull) else { return }
        if panes.count == 2 {
            ComparisonView.place(labels, in: panes)
        } else if let pane = panes.first {
            ComparisonView.place(labels, in: pane, split: canvases[0].split)
        }
    }

    // A click beside the pictures closes the large view.
    override func mouseDown(with event: NSEvent) { superview?.mouseDown(with: event) }
}

/// The picture under a `ZoomView`: a layer, so zooming never draws it again.
private final class PictureView: NSView {
    private var animated: AnimatedImageLayer?
    private var text: PictureText?

    override var isFlipped: Bool { true }

    func add(_ text: PictureText) {
        self.text = text
        text.overlay.frame = bounds
        addSubview(text.overlay)
    }

    func show(_ image: CGImage, frames: Data?, backing: NSColor?) {
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.contents = image
        layer?.contentsGravity = .resize
        layer?.backgroundColor = backing?.cgColor
        guard let frames else { return }
        let made = AnimatedImageLayer(data: frames, view: self, isAskedFor: true) { [weak self] in
            self?.layer?.contents = nil
        }
        made.frame = bounds
        layer?.addSublayer(made)
        animated = made
        made.update()
    }

    // The scroll view handles the mouse, except on text.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let text, text.holdsText(at: text.overlay.convert(point, from: superview)) || text.selected != nil
        else { return nil }
        return super.hitTest(point)
    }
}

/// Keeps a document smaller than its scroll view in the middle.
private final class CenteringClipView: NSClipView {
    override var isFlipped: Bool { true }

    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposed)
        guard let size = documentView?.frame.size else { return rect }
        if size.width < rect.width { rect.origin.x = (size.width - rect.width) / 2 }
        if size.height < rect.height { rect.origin.y = (size.height - rect.height) / 2 }
        return rect
    }
}
