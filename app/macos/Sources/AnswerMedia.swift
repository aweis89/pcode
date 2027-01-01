import AppKit
import AVKit
import ImageIO
import SwiftUI

extension TranscriptTheme {
    var mediaBorder: CGColor { foreground.withAlphaComponent(0.15).cgColor }
}

extension CALayer {
    /// Draw inside the media bounds, without changing the row's measured size.
    func frameInlineMedia() {
        cornerRadius = 8
        cornerCurve = .continuous
        masksToBounds = true
        borderWidth = 1
    }
}

/// A picture, clip, sound or document in an answer. Clicking opens it in the large view, where a
/// clip starts playing; a sound, and a clip's own Play button, play right here. The row sizes it
/// before it is decoded, so the text below never moves. A reused row drops its buttons, so a late
/// decode can never paint a different answer.
final class MarkdownImageButton: NSButton, NSDraggingSource {
    private static let decoder = DispatchQueue(label: "pcode.markdown-images", qos: .userInitiated)
    /// A page takes seconds to draw, and must not hold up the pictures around it.
    private static let pageDecoder = DispatchQueue(label: "pcode.markdown-pages", qos: .userInitiated)

    private(set) var preview: MarkdownImage.Preview
    let kind: MarkdownImage.Kind
    var file: URL { preview.file }
    /// The width its row gives it at rest, which its own frame may not fill.
    var columnWidth: CGFloat = 0
    /// Wider width the row can grow to when expanded in place (`nil` = same as `columnWidth`).
    var expandedColumnWidth: CGFloat?
    /// Grows or shrinks it in place; whoever laid it out decides how.
    var onToggleExpanded: (() -> Void)?

    private let badge = MediaBadge()
    private let playMark = NSImageView()
    private var card: NSStackView?
    private var controls: MediaControls?
    private var animated: AnimatedImageLayer?
    private var playerView: AnswerPlayerView?
    /// Under a clip's picture, from before it plays.
    private(set) var bar: MediaPlayerBar?
    private var inkLightness: CGFloat?
    private var dragStart: NSPoint?
    /// Stands in for the picture until it is decoded, then fades away over it.
    private var placeholder: NSView?

    var player: MediaPlayer? { playerView?.player as? MediaPlayer }
    /// A page that couldn't be drawn may still work when opened.
    private var hasNoPicture = false
    private var isCard: Bool { preview.extent == .card || hasNoPicture }
    /// Whether there is something to look at, not just a path to copy.
    var isShowing: Bool { image != nil || isCard || isWaitingPage }
    /// A page can be opened before its picture is there.
    private var isWaitingPage: Bool { kind == .page && image == nil && preview.extent != .unavailable }

    /// What a click does, for VoiceOver and tooltips.
    var clickName: String {
        let verb = switch kind {
        case .video where player == nil: "Open"
        case .video, .audio: player.map { $0.rate == 0 } ?? true ? "Play" : "Pause"
        case .image, .vector: "Enlarge"
        case .pdf, .page, .other: "Open"
        }
        return "\(verb) \(file.lastPathComponent)"
    }

    /// For VoiceOver, the way of playing it that a click isn't: in the answer, or large.
    var otherAction: (name: String, perform: () -> Void)? {
        guard kind.plays else { return nil }
        if kind == .video, player == nil {
            return ("Play \(file.lastPathComponent) in answer", { [weak self] in self?.play() })
        }
        return ("Open large view of \(file.lastPathComponent)", { [weak self] in self?.openLarge() })
    }

    init(preview: MarkdownImage.Preview) {
        self.preview = preview
        kind = MarkdownImage.Kind(preview.file)
        super.init(frame: .zero)
        cell = StillCell()
        isBordered = false
        // A slot held before the size was known must not blow an icon up to fill it.
        imageScaling = preview.extent == .unknown ? .scaleProportionallyDown : .scaleProportionallyUpOrDown
        alignment = .left
        lineBreakMode = .byTruncatingMiddle
        title = ""
        toolTip = file.path
        target = self
        action = #selector(open)
        wantsLayer = true
        guard preview.extent != .unavailable else {
            showUnavailable()
            return
        }
        layer?.frameInlineMedia()
        if preview.barHeight > 0 {
            let made = MediaPlayerBar()
            made.onPlay = { [weak self] in
                // Whether or not its still has loaded. Only a file that is gone is left to `open`.
                guard let self, !play() else { return }
                open()
            }
            addSubview(made)
            bar = made
            (cell as? StillCell)?.below = preview.barHeight
        }
        isEnabled = kind == .page
        if kind == .page { applyBacking() }
        decode(maxPixels: preview.isExpanded ? 4096 : 1600)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The same file laid out again, perhaps bigger.
    func update(_ preview: MarkdownImage.Preview, theme: TranscriptTheme) {
        layer?.borderColor = theme.mediaBorder
        let grew = preview.isExpanded && !self.preview.isExpanded
        self.preview = preview
        controls?.showExpanded(preview.isExpanded)
        // The first decode is enough for the size in the text, not for a page at full height.
        if grew, image != nil, kind != .page { decode(maxPixels: 4096) }
    }

    private func decode(maxPixels: Int) {
        let mayMove = kind == .image && image == nil
        drawnDark = Self.isAppDark
        (kind == .page ? Self.pageDecoder : Self.decoder).async { [weak self, file, isCard] in
            guard self != nil else { return }
            let still = isCard ? nil : MarkdownImage.thumbnail(file, maxPixels: maxPixels)
            let detail = MarkdownImage.detail(file)
            let frames = mayMove ? MarkdownImage.animation(file) : nil
            let ink = still.flatMap(\.inkLightness)
            DispatchQueue.main.async { [weak self] in
                self?.show(still, detail: detail, frames: frames, inkLightness: ink)
            }
        }
    }

    private func show(_ still: CGImage?, detail: String?, frames: Data?, inkLightness: CGFloat?) {
        isEnabled = true
        if kind == .page, still == nil, image == nil { hasNoPicture = true }
        guard still != nil || isCard else {
            // A bigger copy that failed leaves the first one showing.
            if image == nil { showUnavailable() }
            clearPlaceholder()
            return
        }
        self.inkLightness = inkLightness
        setAccessibilityLabel(clickName)
        if let still {
            image = NSImage(cgImage: still, size: .zero)
            if animated?.contents == nil { imagePosition = .imageOnly }
        } else {
            showCard(detail)
        }
        if let detail, let bar { bar.length = detail }
        if let detail, !isCard, bar == nil, badge.superview == nil {
            badge.stringValue = detail
            addSubview(badge)
        }
        if kind == .video, playMark.superview == nil {
            playMark.image = NSImage(systemSymbolName: "play.circle.fill", accessibilityDescription: nil)
            playMark.symbolConfiguration = .init(pointSize: 44, weight: .regular)
                .applying(.init(paletteColors: [.white, .black.withAlphaComponent(0.55)]))
            addSubview(playMark)
        }
        if let frames, animated == nil {
            // The still would show through a see-through animation.
            let made = AnimatedImageLayer(data: frames, view: self) { [weak self] in self?.imagePosition = .noImage }
            layer?.addSublayer(made)
            animated = made
            made.update()
        }
        applyBacking()
        needsLayout = true
        clearPlaceholder()
    }

    // MARK: Arriving smoothly

    /// Only for a row still being uncovered: one scrolled back to must not fade in again.
    private func showPlaceholderIfArriving() {
        guard placeholder == nil, image == nil, !isCard, preview.extent != .unavailable,
              let row = superview, transcript?.isUncovering(row) == true else { return }
        let view = MediaPlaceholder(frame: bounds)
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        placeholder = view
    }

    private func clearPlaceholder() {
        guard let view = placeholder else { return }
        placeholder = nil
        // macOS can hold a fade back while nobody can see the window, and the picture stays covered.
        guard window?.occlusionState.contains(.visible) == true,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return view.removeFromSuperview() }
        // Above the picture and everything on it, so they all arrive together.
        addSubview(view)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22 / Double(max(0.01, transcript?.reveals.speedMultiplier ?? 1))
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            view.animator().alphaValue = 0
        } completionHandler: { view.removeFromSuperview() }
    }

    // MARK: Appearance

    /// A sound has no picture and some files have no preview: name them instead.
    private func showCard(_ detail: String?) {
        guard card == nil else { return }
        let symbol = NSImageView()
        symbol.image = NSImage(systemSymbolName: kind == .audio ? "play.circle.fill" : kind == .page ? "globe" : "doc", accessibilityDescription: nil)
        symbol.symbolConfiguration = .init(pointSize: kind == .audio ? 24 : 18, weight: .regular)
        symbol.contentTintColor = .secondaryLabelColor
        let name = NSTextField(labelWithString: file.lastPathComponent)
        name.font = .systemFont(ofSize: 13, weight: .medium)
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let size = NSTextField(labelWithString: detail ?? "")
        size.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        size.textColor = .secondaryLabelColor
        let made = CardLabel(views: [symbol, name, size])
        made.spacing = 10
        addSubview(made, positioned: .below, relativeTo: controls)
        card = made
    }

    private func showUnavailable() {
        layer?.borderWidth = 0
        title = "Preview unavailable. Copy path: \(file.path)"
        contentTintColor = .linkColor
    }

    /// Put paper behind a see-through drawing whose lines would vanish into the transcript.
    private func applyBacking() {
        let color: NSColor? = if isCard || bar != nil || isWaitingPage {
            .quaternarySystemFill
        } else {
            Self.backing(inkLightness: inkLightness, isDark: isDark)
        }
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = color?.cgColor }
    }

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    static func backing(inkLightness: CGFloat?, isDark: Bool) -> NSColor? {
        guard let inkLightness else { return nil }
        if isDark, inkLightness < 0.35 { return .white }
        if !isDark, inkLightness > 0.75 { return NSColor(white: 0.12, alpha: 1) }
        return nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if isShowing { applyBacking() }
        // A page has a look of its own for each.
        if kind == .page, image != nil, drawnDark != Self.isAppDark { decode(maxPixels: 1600) }
    }

    /// What the page's picture was asked for in.
    private var drawnDark: Bool?
    private static var isAppDark: Bool { NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    override func layout() {
        super.layout()
        let picture = pictureFrame
        playMark.frame = CGRect(x: picture.midX - 28, y: picture.midY - 28, width: 56, height: 56)
        bar?.frame = CGRect(
            x: 0, y: isFlipped ? picture.maxY : 0, width: bounds.width, height: bounds.height - picture.height)
        badge.sizeToFit()
        badge.frame.origin = CGPoint(x: 8, y: isFlipped ? bounds.height - badge.frame.height - 8 : 8)
        badge.isHidden = playerView != nil || bounds.width < 120 || bounds.height < 60
        playMark.isHidden = playerView != nil
        card?.isHidden = playerView != nil
        if let card {
            let size = card.fittingSize
            card.frame = CGRect(
                x: 14, y: ((bounds.height - size.height) / 2).rounded(),
                width: max(0, min(bounds.width - 28, size.width)), height: size.height)
        }
        // A sound's controls fill its card, so leave the buttons a place beside them.
        playerView?.frame = isCard ? CGRect(x: 0, y: 0, width: max(0, bounds.width - 72), height: bounds.height) : picture
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        animated?.frame = bounds
        CATransaction.commit()
        if let controls {
            controls.setFrameSize(controls.fittingSize)
            let top: CGFloat = isCard ? (bounds.height - controls.frame.height) / 2 : 8
            controls.frame.origin = CGPoint(
                x: bounds.width - controls.frame.width - 8,
                y: isFlipped ? top : bounds.height - controls.frame.height - top)
        }
    }

    /// All of it but a clip's controls.
    private var pictureFrame: CGRect {
        guard bar != nil else { return bounds }
        let below = min(bounds.height, preview.barHeight)
        return CGRect(x: 0, y: isFlipped ? 0 : below, width: bounds.width, height: bounds.height - below)
    }

    // MARK: Hover

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { showControls(true) }
    override func mouseExited(with event: NSEvent) { showControls(false) }

    func showControls(_ shown: Bool) {
        guard shown else {
            controls?.removeFromSuperview()
            controls = nil
            return
        }
        // An icon-sized picture has no room for them; its menu has the same actions.
        guard controls == nil, isShowing, isEnabled, bounds.width >= 160, bounds.height >= 44 else { return }
        let made = MediaControls()
        if canExpand {
            made.add(.expand) { [weak self] in self?.onToggleExpanded?() }
            made.showExpanded(preview.isExpanded)
        }
        made.add(.large) { [weak self] in self?.openLarge() }
        made.add(.more) { [weak self, weak made] in
            guard let self, let made else { return }
            mediaMenu().popUp(positioning: nil, at: CGPoint(x: 0, y: made.bounds.maxY + 4), in: made)
        }
        addSubview(made)
        controls = made
        needsLayout = true
    }

    var canExpand: Bool {
        guard onToggleExpanded != nil, isShowing, !isCard else { return false }
        return preview.isExpanded || preview.canExpand(fitting: columnWidth, expandedWidth: expandedColumnWidth)
    }

    // MARK: Opening and playing

    @objc private func open() {
        if isShowing {
            if let player { return player.rate == 0 ? player.resume() : player.pause() }
            if kind == .audio, play() { return }
            if openLarge() { return }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(file.path, forType: .string)
        [card, playMark, badge, bar].forEach { $0?.removeFromSuperview() }
        animated?.removeFromSuperlayer()
        title = "Path copied: \(file.path)"
        image = nil
        imagePosition = .noImage
    }

    /// Play in the answer.
    @discardableResult func play() -> Bool {
        guard let player = MediaPlayer(file) else { return false }
        let view = AnswerPlayerView(frame: pictureFrame)
        // A sound has nothing to cover.
        view.controlsStyle = bar == nil ? .inline : .none
        view.player = player
        bar?.player = player
        // Over the still, which AppKit draws in a subview of its own, and under the buttons.
        addSubview(view)
        if let controls { addSubview(controls) }
        playerView = view
        needsLayout = true
        player.play()
        return true
    }

    /// Take the player out of the answer, which goes back to its still.
    private func detachPlayer() -> MediaPlayer? {
        let player = player
        bar?.player = nil
        playerView?.player = nil
        playerView?.removeFromSuperview()
        playerView = nil
        needsLayout = true
        return player
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow == nil else { return }
        showControls(false)
        // Scrolled away, or its session closed: never keep talking unseen.
        detachPlayer()?.leave()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        animated?.update()
        if window != nil { showPlaceholderIfArriving() }
    }

    @discardableResult func openLarge() -> Bool {
        let row = superview as? ProseRowView
        let files = row.flatMap { transcript?.answerMedia(around: $0) } ?? []
        let index = files.firstIndex(of: file)
        guard WorkspacePreview.localFile(file) != nil else { return false }
        // Handed over, not shared: this row may scroll away while the large view plays.
        return WorkspacePreview.showMedia(
            index == nil ? [file] : files, at: index ?? 0, player: detachPlayer(),
            ask: transcript?.onAskAbout, source: transcript?.sourceOpener, beside: transcript?.onShowPage, from: self)
    }

    func askAbout() {
        guard let quote = MediaActions.quote(file, at: player?.currentTime()) else { return }
        transcript?.onAskAbout?(quote)
    }

    private var transcript: TranscriptDocumentView? {
        var view = superview
        while let current = view {
            if let found = current as? TranscriptDocumentView { return found }
            view = current.superview
        }
        return nil
    }

    // MARK: Menu, dragging

    override func menu(for event: NSEvent) -> NSMenu? {
        let rest = transcript?.menu(for: event)
        guard isShowing else { return rest }
        let menu = mediaMenu()
        // The answer's own items still apply to a picture in it.
        if let rest, !rest.items.isEmpty {
            menu.addItem(.separator())
            for item in rest.items {
                rest.removeItem(item)
                menu.addItem(item)
            }
        }
        return menu
    }

    private func mediaMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if canExpand {
            menu.addItem(BlockMenuItem(preview.isExpanded ? "Shrink in Answer" : "Expand in Answer") { [weak self] in
                self?.onToggleExpanded?()
            })
        }
        menu.addItem(BlockMenuItem("Open Large View") { [weak self] in self?.openLarge() })
        menu.addItem(.separator())
        let time = player?.currentTime()
        if transcript?.onAskAbout != nil {
            menu.addItem(BlockMenuItem(MediaActions.askTitle(at: time)) { [weak self] in self?.askAbout() })
        }
        MediaActions.addItems(for: file, at: time, to: menu, from: self)
        return menu
    }

    // Not NSButton's own tracking loop, which would swallow a drag.
    override func mouseDown(with event: NSEvent) {
        // A player has clicks of its own.
        dragStart = isEnabled && playerView == nil ? event.locationInWindow : nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, isShowing,
              hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 else { return }
        dragStart = nil
        let item = NSDraggingItem(pasteboardWriter: file as NSURL)
        let icon = isCard ? NSWorkspace.shared.icon(forFile: file.path) : image
        let size = isCard ? CGSize(width: 48, height: 48) : MarkdownImage.enlarged(
            bounds.size, in: CGSize(width: 200, height: 200))
        let point = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(
            CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height),
            contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        guard dragStart != nil else { return }
        dragStart = nil
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        sendAction(action, to: target)
    }

    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation { .copy }
}

/// Plays one file an answer shows, in the answer or the large view, from where the reader left it.
/// Only one is heard at a time, however it was started: AVKit's own buttons count too.
final class MediaPlayer: AVPlayer {
    /// What was in the file: an agent often makes a new cut under the same name.
    private struct Version: Equatable {
        let modified: Date?
        let size: Int?

        init(_ file: URL) {
            let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
            modified = attributes?[.modificationDate] as? Date
            size = attributes?[.size] as? Int
        }
    }

    private static var places: [String: (version: [Version], time: CMTime)] = [:]
    private static weak var active: MediaPlayer?

    private let path: String
    private let version: [Version]
    private var observation: NSKeyValueObservation?
    private var ending: NSObjectProtocol?

    convenience init?(_ file: URL) {
        guard let asset = MarkdownImage.player(file) else { return nil }
        self.init(AVPlayerItem(asset: asset), of: [file])
    }

    /// Two clips next to each other, over and over: a change in a short motion takes a few looks.
    convenience init?(comparing files: [URL]) {
        guard let item = ClipPair(files)?.item() else { return nil }
        self.init(item, of: files)
        actionAtItemEnd = .none
        ending = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Played backward, the start is an end too: going back to it would never stop.
                self.rate < 0 ? self.pause() : self.move(to: .zero)
            }
        }
    }

    private init(_ item: AVPlayerItem, of files: [URL]) {
        path = files.map(\.path).joined(separator: "\n")
        version = files.map(Version.init)
        // Not `init(playerItem:)`, which calls `init()` on this class.
        super.init()
        replaceCurrentItem(with: item)
        observation = observe(\.rate) { player, _ in
            DispatchQueue.main.async { [weak player] in
                guard let player, player.rate != 0 else { return }
                MediaPlayer.pauseOthers(than: player)
                MediaPlayer.active = player
            }
        }
        if let place = Self.places[path], place.version == version { move(to: place.time) }
    }

    deinit { ending.map(NotificationCenter.default.removeObserver) }

    static func pauseOthers(than player: MediaPlayer?) {
        if let active, active !== player { active.pause() }
    }

    private func isEnd(_ time: CMTime) -> Bool { currentItem.map { time >= $0.duration } ?? true }

    private func move(to time: CMTime) { seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) }

    /// Play on, or again from the start: `play()` does nothing at the end.
    func resume() {
        if isEnd(currentTime()) { move(to: .zero) }
        play()
    }

    /// Stop, and remember where (or `time`) for the next time the file plays.
    func leave(at time: CMTime? = nil) {
        pause()
        let place = time ?? currentTime()
        Self.places[path] = isEnd(place) ? nil : (version, place)
    }
}

/// Draws a clip's still above its controls, not in the middle of both.
private final class StillCell: NSButtonCell {
    var below: CGFloat = 0

    override func imageRect(forBounds rect: NSRect) -> NSRect {
        // Its button is flipped, so the picture starts at the top.
        super.imageRect(forBounds: CGRect(
            x: rect.minX, y: rect.minY, width: rect.width, height: max(0, rect.height - below)))
    }
}

/// The quiet panel held where a picture is about to be.
final class MediaPlaceholder: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.backgroundColor = NSColor(white: isDark ? 0.17 : 0.92, alpha: 1).cgColor
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The player inside an answer. Scrolling over it moves the transcript, not the playhead.
final class AnswerPlayerView: ClipPlayerView {
    // The views AVKit puts inside keep a scroll to themselves.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return NSApp.currentEvent?.type == .scrollWheel && hit != nil ? self : hit
    }

    override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }
}

/// Frames of a GIF, APNG or animated WebP, drawn only while someone can see them. With Reduce
/// Motion on, the still under it shows instead.
final class AnimatedImageLayer: CALayer {
    private let data: Data
    private weak var view: NSView?
    private var isRunning = false
    private var observer: NSObjectProtocol?
    /// The large view was asked for, so it moves there whatever the setting.
    private let isAskedFor: Bool
    /// The first frame is about to show, so whatever stood in for it can go.
    private let onStart: () -> Void

    init(data: Data, view: NSView, isAskedFor: Bool = false, onStart: @escaping () -> Void) {
        self.data = data
        self.view = view
        self.isAskedFor = isAskedFor
        self.onStart = onStart
        super.init()
        contentsGravity = .resizeAspect
        actions = ["contents": NSNull()]
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.update() }
    }

    override init(layer: Any) {
        data = Data()
        isAskedFor = false
        onStart = {}
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { observer.map(NotificationCenter.default.removeObserver) }

    private var isWanted: Bool {
        view?.window?.occlusionState.contains(.visible) == true
            && (isAskedFor || !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func update() {
        guard !isRunning, isWanted else { return }
        let status = CGAnimateImageDataWithBlock(data as CFData, nil) { [weak self] _, frame, stop in
            guard let self, isWanted else {
                self?.isRunning = false
                stop.pointee = true
                return
            }
            if contents == nil { onStart() }
            contents = frame
        }
        isRunning = status == noErr
    }
}

/// The name on a card. The button under it takes the clicks.
private final class CardLabel: NSStackView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// How long a clip runs or a document is, over its corner.
private final class MediaBadge: NSTextField {
    init() {
        super.init(frame: .zero)
        isEditable = false
        isSelectable = false
        isBezeled = false
        drawsBackground = false
        font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        textColor = .white
        alignment = .center
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        layer?.cornerRadius = 4
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func sizeToFit() {
        super.sizeToFit()
        frame.size.width += 8
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The buttons over a picture while the pointer is on it.
final class MediaControls: NSStackView {
    enum Role {
        case expand, large, more
    }

    private(set) var expandButton: MediaIconButton?
    private(set) var largeButton: MediaIconButton?

    /// With all three buttons, for what must keep clear of them.
    static let width: CGFloat = 82

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 2
        edgeInsets = NSEdgeInsets(top: 3, left: 3, bottom: 3, right: 3)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        layer?.cornerRadius = 7
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func add(_ role: Role, _ perform: @escaping () -> Void) {
        let button = switch role {
        case .expand: MediaIconButton(BlockActionButton.expandWidthSymbol, BlockActionButton.expandWidthTitle, perform)
        case .large: MediaIconButton("rectangle.center.inset.filled", "Open large view", perform)
        case .more: MediaIconButton("ellipsis", "More", perform)
        }
        switch role {
        case .expand: expandButton = button
        case .large: largeButton = button
        case .more: break
        }
        addArrangedSubview(button)
    }

    func showExpanded(_ expanded: Bool) {
        expandButton?.show(
            expanded ? BlockActionButton.collapseWidthSymbol : BlockActionButton.expandWidthSymbol,
            expanded ? BlockActionButton.collapseWidthTitle : BlockActionButton.expandWidthTitle)
    }
}

/// A white symbol over a picture or the large view's scrim.
final class MediaIconButton: NSButton {
    private let perform: () -> Void

    init(_ symbol: String, _ label: String, _ perform: @escaping () -> Void) {
        self.perform = perform
        super.init(frame: .zero)
        isBordered = false
        imagePosition = .imageOnly
        contentTintColor = .white
        target = self
        action = #selector(pressed)
        show(symbol, label)
        widthAnchor.constraint(equalToConstant: 24).isActive = true
        heightAnchor.constraint(equalToConstant: 22).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ symbol: String, _ label: String) {
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        toolTip = label
        setAccessibilityLabel(label)
    }

    @objc private func pressed() { perform() }
}

final class BlockMenuItem: NSMenuItem {
    private let perform: () -> Void

    init(_ title: String, _ perform: @escaping () -> Void) {
        self.perform = perform
        super.init(title: title, action: #selector(chosen), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func chosen() { perform() }
}

/// What can be done with a file an answer shows, in its menu and in the large view.
@MainActor enum MediaActions {
    static func askTitle(at time: CMTime?) -> String {
        time.map { "Add \(MarkdownImage.timestamp($0.seconds)) to Message" } ?? "Add to Message"
    }

    /// The file as the composer's quote: the agent opens it by path, at the moment picked.
    static func quote(_ file: URL, at time: CMTime? = nil) -> ComposerQuote? {
        let moment = time.map { " at \(MarkdownImage.timestamp($0.seconds, exact: true))" } ?? ""
        return ComposerQuote(text: "\(file.lastPathComponent)\(moment) (\(file.path))", origin: .reply)
    }

    static func addItems(for file: URL, at time: CMTime?, to menu: NSMenu, from view: NSView) {
        menu.addItem(BlockMenuItem("Copy") { copy(file) })
        if let time, MarkdownImage.Kind(file) == .video {
            menu.addItem(BlockMenuItem("Copy This Frame") { copyFrame(of: file, at: time) })
        }
        if WebPage.isPage(file) {
            menu.addItem(BlockMenuItem("Open in Browser") { WebPage.openInBrowser(file) })
        }
        menu.addItem(BlockMenuItem("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(file.path, forType: .string)
        })
        menu.addItem(BlockMenuItem("Share…") { [weak view] in view.map { share(file, from: $0) } })
        menu.addItem(BlockMenuItem("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) })
    }

    /// The file, for Finder and chat apps, and the picture itself for editors that take one.
    static func copy(_ file: URL, to board: NSPasteboard = .general) {
        DispatchQueue.global(qos: .userInitiated).async {
            let png = MarkdownImage.png(file)
            DispatchQueue.main.async {
                let item = NSPasteboardItem()
                item.setString(file.absoluteString, forType: .fileURL)
                if let png { item.setData(png, forType: .png) }
                board.clearContents()
                board.writeObjects([item])
            }
        }
    }

    static func copyFrame(of file: URL, at time: CMTime) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let frame = MarkdownImage.frame(of: file, at: time, maxPixels: 8192),
                  let png = NSBitmapImageRep(cgImage: frame).representation(using: .png, properties: [:])
            else { return }
            DispatchQueue.main.async {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setData(png, forType: .png)
            }
        }
    }

    static func share(_ file: URL, from view: NSView) {
        NSSharingServicePicker(items: [file]).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }
}

struct AnswerImage: View {
    @State private var preview: MarkdownImage.Preview

    let theme: TranscriptTheme

    init(preview: MarkdownImage.Preview, theme: TranscriptTheme) {
        _preview = State(initialValue: preview)
        self.theme = theme
    }

    var body: some View {
        AnswerImageView(preview: preview, theme: theme) { preview.isExpanded.toggle() }
    }
}

private struct AnswerImageView: NSViewRepresentable {
    let preview: MarkdownImage.Preview
    let theme: TranscriptTheme
    let onToggleExpanded: () -> Void

    func makeNSView(context: Context) -> MarkdownImageButton { MarkdownImageButton(preview: preview) }

    func updateNSView(_ view: MarkdownImageButton, context: Context) {
        view.onToggleExpanded = onToggleExpanded
        view.update(preview, theme: theme)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownImageButton, context: Context) -> CGSize? {
        // Never the button's own size, which is the decoded image's, up to 1600 points wide.
        let width = proposal.width.flatMap { $0.isFinite ? max(1, $0) : nil }
        nsView.columnWidth = width ?? 480
        return preview.size(fitting: width ?? 480)
    }
}
