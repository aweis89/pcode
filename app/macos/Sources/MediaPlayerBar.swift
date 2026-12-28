import AppKit
import AVKit

/// A clip's controls, in a strip under its picture. AVKit's own go over the picture, where on a
/// clip as narrow as a phone they hide most of it.
final class MediaPlayerBar: NSView, TranscriptControl {
    static let height: CGFloat = 32

    /// Plays, pauses and is scrubbed here. Without one the bar is a still's: Play starts it.
    var player: MediaPlayer? { didSet { if player !== oldValue { observe(oldValue) } } }
    /// Play was pressed with no player yet.
    var onPlay: () -> Void = {}
    /// Opens the clip large, for one with no buttons of its own over it.
    var onEnlarge: (() -> Void)? { didSet { needsLayout = true } }
    /// How long the clip runs, for before there is a player to ask.
    var length = "" { didSet { refresh() } }

    /// Tell the time in hundredths, and keep up with it when played slowly. Set before `player`.
    var isExact = false

    private(set) lazy var playButton = BarButton("play.fill", "Play") { [weak self] in self?.togglePlaying() }
    private lazy var muteButton = BarButton("speaker.wave.2.fill", "Mute") { [weak self] in self?.toggleMuted() }
    private lazy var speedButton = BarButton("gauge.with.dots.needle.67percent", "Playback speed") { [weak self] in self?.chooseSpeed() }
    private(set) lazy var enlargeButton = BarButton("rectangle.center.inset.filled", "Open large view") { [weak self] in
        self?.onEnlarge?()
    }
    private(set) lazy var position = BarSlider("Position") { [weak self] in self?.scrub(to: $0) }
    private lazy var volume = BarSlider("Volume") { [weak self] in
        self?.player?.volume = Float($0)
        self?.player?.isMuted = false
    }
    private let clock = NSTextField(labelWithString: "")
    private var ticks: Any?
    private var observations: [NSKeyValueObservation] = []
    private var hasSound = false
    /// Where the reader dragged to while an earlier seek was still on its way.
    private var wanted: CMTime?
    private var isSeeking = false
    /// How fast it was playing when the drag began, so it goes on like that after.
    private var resumes: Float?

    override init(frame: NSRect) {
        super.init(frame: frame)
        clock.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        clock.textColor = .secondaryLabelColor
        clock.lineBreakMode = .byClipping
        for view in [playButton, position, clock, speedButton, muteButton, volume, enlargeButton] { addSubview(view) }
        position.onRelease = { [weak self] in self?.endScrub() }
        setAccessibilityElement(false)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        // A player must not outlive its observer's token.
        if let ticks { player?.removeTimeObserver(ticks) }
    }

    /// In the order Tab goes through them.
    var controls: [NSView] { [playButton, position, speedButton, muteButton, volume, enlargeButton] }

    // MARK: Following the player

    private func observe(_ old: MediaPlayer?) {
        ticks.map { old?.removeTimeObserver($0) }
        ticks = nil
        observations = []
        wanted = nil
        isSeeking = false
        resumes = nil
        hasSound = false
        defer { refresh() }
        guard let player else { return }
        ticks = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: isExact ? 60 : 15), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        let changed: @Sendable () -> Void = { [weak self] in DispatchQueue.main.async { self?.refresh() } }
        observations = [
            player.observe(\.rate) { _, _ in changed() },
            player.observe(\.isMuted) { _, _ in changed() },
        ]
        guard let item = player.currentItem else { return }
        observations.append(item.observe(\.status) { _, _ in changed() })
        Task { [weak self, asset = item.asset] in
            let tracks = try? await asset.loadTracks(withMediaType: .audio)
            guard let self, self.player === player else { return }
            hasSound = tracks?.isEmpty == false
            refresh()
        }
    }

    private var duration: Double? {
        guard let seconds = player?.currentItem?.duration.seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    private func refresh() {
        let isPlaying = resumes != nil || player.map { $0.rate != 0 } == true
        playButton.show(isPlaying ? "pause.fill" : "play.fill", isPlaying ? "Pause" : "Play")
        let now = (wanted ?? player?.currentTime())?.seconds ?? 0
        position.isEnabled = duration != nil
        if !position.isDragging { position.doubleValue = duration.map { now / $0 } ?? 0 }
        let whole = duration.map { MarkdownImage.timestamp($0, exact: isExact) } ?? length
        clock.stringValue = player == nil ? length : "\(MarkdownImage.timestamp(now, exact: isExact)) / \(whole)"
        position.setAccessibilityValueDescription(clock.stringValue)
        muteButton.show(isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", isMuted ? "Unmute" : "Mute")
        if !volume.isDragging { volume.doubleValue = isMuted ? 0 : Double(player?.volume ?? 1) }
        needsLayout = true
    }

    // MARK: Layout

    /// The narrower the clip, the fewer controls: a phone's has room for little more than the
    /// playhead and the time.
    override func layout() {
        super.layout()
        let middle = bounds.midY
        func place(_ view: NSView, x: CGFloat, width: CGFloat, height: CGFloat) {
            view.frame = CGRect(x: x, y: (middle - height / 2).rounded(), width: width, height: height)
        }
        place(playButton, x: 4, width: 26, height: 24)
        var right = bounds.width - 8
        func trailing(_ view: NSView, width: CGFloat, height: CGFloat, if shown: Bool) {
            view.isHidden = !shown
            guard shown else { return }
            right -= width
            place(view, x: right, width: width, height: height)
            right -= 6
        }
        let isPlayable = player != nil
        trailing(enlargeButton, width: 24, height: 24, if: onEnlarge != nil)
        trailing(volume, width: 64, height: 20, if: isPlayable && hasSound && bounds.width >= 420)
        trailing(muteButton, width: 24, height: 24, if: isPlayable && hasSound && bounds.width >= 180)
        trailing(speedButton, width: 24, height: 24, if: isPlayable && bounds.width >= 260)
        trailing(clock, width: ceil(clock.fittingSize.width), height: clock.fittingSize.height, if: bounds.width >= 120)
        position.isHidden = right - 34 < 24
        place(position, x: 34, width: max(0, right - 34), height: 20)
    }

    // MARK: Playing

    func togglePlaying() {
        guard let player else { return onPlay() }
        player.rate == 0 ? player.resume() : player.pause()
    }

    private var isMuted: Bool { player?.isMuted == true || player?.volume == 0 }

    func toggleMuted() {
        guard let player else { return }
        let silent = isMuted
        if silent, player.volume == 0 { player.volume = 1 }
        player.isMuted = !silent
        refresh()
    }

    private func chooseSpeed() {
        guard let player else { return }
        let menu = NSMenu()
        for speed in [0.1, 0.25, 0.5, 1, 1.25, 1.5, 2] as [Float] {
            let item = BlockMenuItem("\(speed.formatted())×") { [weak player] in
                // The rate it plays at from now on, and right away if it is playing.
                player?.defaultRate = speed
                if player?.rate != 0 { player?.rate = speed }
            }
            item.state = player.defaultRate == speed ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: speedButton.bounds.maxY + 4), in: speedButton)
    }

    private func scrub(to fraction: Double) {
        guard let player, let duration else { return }
        if player.rate != 0 {
            resumes = player.rate
            player.pause()
        }
        wanted = CMTime(seconds: fraction * duration, preferredTimescale: 600)
        seek()
    }

    /// One seek at a time, always to the newest place, so the picture keeps up with a drag.
    private func seek() {
        guard let player, let wanted, !isSeeking else { return refresh() }
        isSeeking = true
        player.seek(to: wanted, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.player === player else { return }
                self.isSeeking = false
                if self.wanted == wanted { self.wanted = nil } else { self.seek() }
                self.refresh()
            }
        }
        refresh()
    }

    private func endScrub() {
        guard let rate = resumes else { return }
        resumes = nil
        player?.rate = rate
    }

    // A miss between the controls is not a click on the picture, or beside the large view.
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
}

final class BarButton: NSButton {
    private let perform: () -> Void

    init(_ symbol: String, _ label: String, _ perform: @escaping () -> Void) {
        self.perform = perform
        super.init(frame: .zero)
        isBordered = false
        imagePosition = .imageOnly
        contentTintColor = .labelColor
        target = self
        action = #selector(pressed)
        show(symbol, label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ symbol: String, _ label: String) {
        guard toolTip != label else { return }
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        toolTip = label
        setAccessibilityLabel(label)
    }

    @objc private func pressed() { perform() }
}

/// A slider from 0 to 1. Scrolling over it moves the transcript, not its knob.
final class BarSlider: NSSlider {
    private let move: (Double) -> Void
    var onRelease: () -> Void = {}
    private(set) var isDragging = false

    init(_ label: String, _ move: @escaping (Double) -> Void) {
        self.move = move
        super.init(frame: .zero)
        minValue = 0
        maxValue = 1
        controlSize = .small
        isContinuous = true
        target = self
        action = #selector(moved)
        setAccessibilityLabel(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// From the keyboard or VoiceOver, where there is no drag to end.
    @objc private func moved() {
        move(doubleValue)
        onRelease()
    }

    // Followed here, not by AppKit: whether its `mouseDown` returns at once or when the button
    // is let go depends on the macOS version, and the player has to know when a drag ends.
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isDragging = true
        follow(event)
    }

    override func mouseDragged(with event: NSEvent) {
        if isDragging { follow(event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        follow(event)
        isDragging = false
        onRelease()
    }

    /// Put the middle of the knob under the pointer.
    private func follow(_ event: NSEvent) {
        let knob = (cell as? NSSliderCell)?.knobRect(flipped: isFlipped).width ?? 0
        let x = convert(event.locationInWindow, from: nil).x
        doubleValue = min(1, max(0, (x - knob / 2) / max(1, bounds.width - knob)))
        move(doubleValue)
    }

    override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }
}

/// A clip's picture. With its controls in a `MediaPlayerBar`, AVKit leaves clicks and keys alone
/// too, so they are here: click or Space plays and pauses, the arrows step through the frames,
/// and J, K and L play back, stop and play on.
class ClipPlayerView: AVPlayerView {
    private var clip: MediaPlayer? { controlsStyle == .none ? player as? MediaPlayer : nil }

    override var acceptsFirstResponder: Bool { true }

    private func toggle(_ clip: MediaPlayer) { clip.rate == 0 ? clip.resume() : clip.pause() }

    override func mouseDown(with event: NSEvent) {
        guard let clip else { return super.mouseDown(with: event) }
        window?.makeFirstResponder(self)
        if event.clickCount == 1 { toggle(clip) }
    }

    override func keyDown(with event: NSEvent) {
        guard let clip, event.modifierFlags.isDisjoint(with: [.command, .option, .control]) else {
            return super.keyDown(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case " ": if !event.isARepeat { toggle(clip) }
        case "\u{F702}": step(clip, by: -1)
        case "\u{F703}": step(clip, by: 1)
        case "j": clip.rate = clip.rate < 0 ? max(-8, clip.rate * 2) : -1
        case "k": clip.pause()
        case "l": if clip.rate > 0 { clip.rate = min(8, clip.rate * 2) } else { clip.resume() }
        default: super.keyDown(with: event)
        }
    }

    private func step(_ clip: MediaPlayer, by frames: Int) {
        clip.pause()
        clip.currentItem?.step(byCount: frames)
    }
}
