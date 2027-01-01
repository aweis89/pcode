import AppKit
import Combine
import CoreMedia
import ScreenCaptureKit

/// How the part of the virtual display holding a session's windows sits in a view.
struct GUIStageLayout: Equatable {
    /// The part of the display shown, in global points.
    let crop: CGRect
    let view: CGSize

    /// Between the picture and the edges of the view, where its outline and shadow go.
    static let inset: CGFloat = 20
    /// A macOS window's corners, or a little rounder: the display behind them is black.
    static let cornerRadius: CGFloat = 12

    /// Just the session's windows, so an app fills the view rather than a corner of a desktop.
    static func crop(windows: [CGRect], display: CGRect) -> CGRect? {
        let shown = windows.map { $0.intersection(display) }.filter { !$0.isNull && $0.width > 1 && $0.height > 1 }
        guard let first = shown.first else { return nil }
        return shown.dropFirst().reduce(first) { $0.union($1) }.integral
    }

    var scale: CGFloat {
        guard crop.width > 0, crop.height > 0 else { return 0 }
        // Bigger than life only looks blurry.
        let room = CGSize(width: view.width - 2 * Self.inset, height: view.height - 2 * Self.inset)
        return max(0, min(room.width / crop.width, room.height / crop.height, 1))
    }

    /// Where the picture goes, in the view's top-left coordinates: a little above the middle,
    /// where a window on a desktop looks centered.
    var picture: CGRect {
        let size = CGSize(width: crop.width * scale, height: crop.height * scale)
        return CGRect(
            x: ((view.width - size.width) / 2).rounded(),
            y: (Self.inset + max(0, view.height - size.height - 2 * Self.inset) * 0.4).rounded(),
            width: size.width, height: size.height)
    }

    /// The global point under a point of the view, or nil beside the picture.
    func global(_ point: CGPoint) -> CGPoint? {
        guard scale > 0, picture.contains(point) else { return nil }
        return CGPoint(x: crop.minX + (point.x - picture.minX) / scale, y: crop.minY + (point.y - picture.minY) / scale)
    }

    func local(_ point: CGPoint) -> CGPoint {
        CGPoint(x: picture.minX + (point.x - crop.minX) * scale, y: picture.minY + (point.y - crop.minY) * scale)
    }
}

/// What the line around the picture says.
enum GUIStageOutline: Equatable {
    case idle, agent, recording, held

    /// Holding the apps ends a recording. One under way outranks the agent, since only the agent records.
    static func resolve(held: Bool, recording: Bool, userDriving: Bool, agentActive: Bool) -> Self {
        if held { return .held }
        if recording { return .recording }
        return agentActive && !userDriving ? .agent : .idle
    }

    var width: CGFloat { self == .idle ? 1 : 2 }

    func color(accent: NSColor) -> NSColor {
        switch self {
        case .idle: .gray.withAlphaComponent(0.35)
        case .agent: accent
        case .recording: .systemRed
        case .held: .systemOrange
        }
    }
}

/// A session's sandboxed apps, live: shows their windows and passes the user's mouse and
/// keys to them. Only what the session launched is ever captured or sent input.
@MainActor
final class GUISandboxSurface: NSView, LiveSurface {
    /// Weak: the session owns this view.
    private weak var session: GUISandboxSession?
    private let picture = CALayer()
    /// Around the picture, with its shadow.
    private let outline = CALayer()
    private var state = GUIStageOutline.idle
    private var control: AnyCancellable?
    /// The accent of the views around this one, which may be their session's own.
    var accent = NSColor.controlAccentColor {
        didSet { if accent != oldValue { shade() } }
    }
    private let pointer = LiveAgentOverlay()
    private let stream = GUISandboxStream()
    private var watching: Task<Void, Never>?
    /// The app each button went down in; it gets the drag and the release.
    private var pressed: [GUIInput.Button: pid_t] = [:]
    /// The left button is down as a right click.
    private var isControlClick = false
    private var target: pid_t?
    private var lastPoint = CGPoint.zero
    private var holding: Timer?
    private var fit = GUIStageFit()

    init(session: GUISandboxSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        picture.contentsGravity = .resize
        picture.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull()]
        picture.masksToBounds = true
        picture.cornerCurve = .continuous
        outline.actions = ["bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull(), "borderWidth": NSNull(), "hidden": NSNull(), "shadowPath": NSNull()]
        outline.cornerCurve = .continuous
        outline.isHidden = true
        outline.shadowColor = .black
        outline.shadowRadius = 14
        outline.shadowOffset = CGSize(width: 0, height: 6)
        layer?.addSublayer(outline)
        layer?.addSublayer(picture)
        layer?.addSublayer(pointer)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("GUI Sandbox apps")
        stream.onFrame = { [weak self] surface in self?.show(surface) }
        let recording = session.$recorder
            .map { $0?.$isRecording.eraseToAnyPublisher() ?? Just(false).eraseToAnyPublisher() }.switchToLatest()
        control = session.$paused.combineLatest(recording, session.$userDriving, session.$agentActive)
            .map { GUIStageOutline.resolve(held: $0, recording: $1, userDriving: $2, agentActive: $3) }
            .removeDuplicates()
            .sink { [weak self] in self?.outline($0) }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var stage: GUIStageLayout? { stream.crop.map { GUIStageLayout(crop: $0, view: bounds.size) } }

    private func show(_ surface: IOSurface) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        place()
        picture.contents = surface
        outline.isHidden = false
        CATransaction.commit()
        guard session?.hasPicture == false else { return }
        session?.hasPicture = true
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        for layer in [outline, picture] {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.duration = 0.15
            layer.add(fade, forKey: "appear")
        }
    }

    private func place() {
        guard let stage, outline.frame != stage.picture.insetBy(dx: -outline.borderWidth, dy: -outline.borderWidth) else { return }
        picture.frame = stage.picture
        picture.cornerRadius = GUIStageLayout.cornerRadius * stage.scale
        let gap = outline.borderWidth
        outline.frame = stage.picture.insetBy(dx: -gap, dy: -gap)
        outline.cornerRadius = picture.cornerRadius + gap
        let radius = min(outline.cornerRadius, outline.bounds.width / 2, outline.bounds.height / 2)
        outline.shadowPath = CGPath(
            roundedRect: outline.bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    private func outline(_ state: GUIStageOutline) {
        self.state = state
        if state == .held { pointer.hide() }
        outline.borderWidth = state.width
        shade()
        place()
    }

    override func layout() {
        super.layout()
        pointer.frame = bounds
        place()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        shade()
    }

    private func shade() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        outline.shadowOpacity = dark ? 0.5 : 0.22
        effectiveAppearance.performAsCurrentDrawingAppearance {
            outline.borderColor = state.color(accent: accent).cgColor
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        shade()
        watching?.cancel()
        guard window != nil else {
            letGo()
            blank()
            session?.onAgentPoint = nil
            return
        }
        session?.onAgentPoint = { [weak self] point in
            guard let self, let stage else { return }
            pointer.move(to: stage.local(point), pressed: true)
        }
        fit = GUIStageFit()
        // Windows open, move and close whenever the app likes.
        watching = Task { [weak self] in
            if let self, picture.contents == nil, session?.hasPicture == true { session?.hasPicture = false }
            while !Task.isCancelled {
                guard let self else { return }
                await self.follow()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func blank() {
        stream.stop()
        picture.contents = nil
        outline.isHidden = true
        pointer.hide()
    }

    private func follow() async {
        guard let session, let id = VirtualDisplay.shared.displayID, let display = VirtualDisplay.shared.bounds, !session.takenOver else {
            blank()
            return
        }
        guard VirtualDisplayCapture.hasScreenRecording else {
            session.streamProblem = "Pcode needs Screen Recording permission to show the app here."
            return
        }
        let limited = GUISandboxPermission.accessibility.isLimitedToChosenApps
        if session.inputLimited != limited { session.inputLimited = limited }
        let scope = session.captureScope()
        let onScreen = session.onScreenWindows()
        fitPanel(to: onScreen, of: session)
        let windows = onScreen.map(\.frame)
        let crop = GUIStageLayout.crop(windows: windows, display: display)
        if session.hasWindows != (crop != nil) { session.hasWindows = crop != nil }
        guard let crop else { return }
        do {
            try await stream.show(crop, of: display, id: id, scope: scope)
            if session.streamProblem != nil { session.streamProblem = nil }
        } catch {
            session.streamProblem = error.localizedDescription
        }
        if window == nil { blank() }  // Hidden while it was starting.
    }

    /// Ask for a panel that shows the apps at their own size, though not while the user is
    /// using them or resizing the window.
    private func fitPanel(to windows: [GUIWindow], of session: GUISandboxSession) {
        guard bounds.height > 0, window?.inLiveResize != true, !session.userDriving,
              let wanted = session.fit(windows, height: bounds.height) else { return }
        if let width = fit.settle(on: wanted, at: .now) { session.fitWidth = width }
    }

    // MARK: Input

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func global(_ event: NSEvent) -> CGPoint? { stage?.global(convert(event.locationInWindow, from: nil)) }

    /// The session's app under a point, as an agent's click would find it.
    private func owner(at point: CGPoint) -> pid_t? {
        guard let session, !session.takenOver else { return nil }
        // Another session's window may be in front on the shared display, but isn't in this
        // picture. The event goes to this session's process alone, so it is no obstacle.
        guard case .success(let pid) = GUIGuards.owner(
            at: point, windows: session.onScreenWindows().map { ($0.pid, $0.frame) },
            allows: { session.allows($0) }) else { return nil }
        return pid
    }

    /// Whether the app is still this session's to send to: its number may be another's by now.
    private func mayDrive(_ pid: pid_t) -> Bool { session.map { !$0.takenOver && $0.allows(pid) } ?? false }

    /// A button held still sends no events, but the user is still driving.
    private func hold() {
        holding?.invalidate()
        holding = nil
        guard !pressed.isEmpty else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.session?.userActed() }
        }
        RunLoop.main.add(timer, forMode: .common)
        holding = timer
    }

    /// The view is going away with a button down: nobody else will let go of it.
    private func letGo() {
        for (button, pid) in pressed where mayDrive(pid) {
            GUIInput.pointer(button.events.up, at: lastPoint, pid: pid, button: button, clicks: 1, flags: [])
        }
        pressed = [:]
        hold()
    }

    private func press(_ event: NSEvent, _ button: GUIInput.Button) {
        window?.makeFirstResponder(self)
        guard let point = global(event), let pid = owner(at: point), session?.blocksUser() != true else { return }
        session?.userActed()
        pointer.hide()
        if let deviceHub = session?.deviceHub, deviceHub.pid == pid {
            target = pid
            if button == .left { _ = deviceHub.press(at: point) }
            return
        }
        if session?.inputLimited == true {
            target = pid
            if button == .left { _ = AXElement.control(at: point, pid: pid)?.pressOrFocus() }
            return
        }
        // In the background a Catalyst app ignores a ⌃-click, but not the right click it stands for.
        if button == .left {
            isControlClick = event.modifierFlags.contains(.control) && AXElement.application(pid).isBackgroundCatalyst
        }
        let button = button == .left && isControlClick ? .right : button
        (pressed[button], target, lastPoint) = (pid, pid, point)
        hold()
        GUIInput.pointer(button.events.down, at: point, pid: pid, button: button, clicks: event.clickCount, flags: event.cgFlags)
    }

    private func follow(_ event: NSEvent, _ button: GUIInput.Button, up: Bool) {
        let button = button == .left && isControlClick ? .right : button
        guard let pid = pressed[button] else { return }
        if up {
            pressed[button] = nil
            hold()
        }
        guard mayDrive(pid), let stage else { return }
        // Off the picture too: a drag that leaves it still ends somewhere.
        let local = convert(event.locationInWindow, from: nil), shown = stage.picture
        let inside = CGPoint(
            x: min(max(local.x, shown.minX), shown.maxX - 1), y: min(max(local.y, shown.minY), shown.maxY - 1))
        guard let point = stage.global(inside) else { return }
        session?.userActed()
        lastPoint = point
        GUIInput.pointer(
            up ? button.events.up : button.events.drag, at: point, pid: pid, button: button,
            clicks: event.clickCount, flags: event.cgFlags)
    }

    override func mouseDown(with event: NSEvent) { press(event, .left) }
    override func mouseDragged(with event: NSEvent) { follow(event, .left, up: false) }
    override func mouseUp(with event: NSEvent) { follow(event, .left, up: true) }
    override func rightMouseDown(with event: NSEvent) { press(event, .right) }
    override func rightMouseDragged(with event: NSEvent) { follow(event, .right, up: false) }
    override func rightMouseUp(with event: NSEvent) { follow(event, .right, up: true) }

    override func mouseMoved(with event: NSEvent) {
        // Hovering is no reason to hold the agent off, and would disturb it mid-action.
        guard session?.userDriving == true, let point = global(event), let target, mayDrive(target),
              target != session?.deviceHub?.pid else { return }
        GUIInput.pointer(.mouseMoved, at: point, pid: target, button: .left, clicks: 0, flags: event.cgFlags)
    }

    override func scrollWheel(with event: NSEvent) {
        guard session?.inputLimited != true, let stage, let point = global(event), let pid = owner(at: point) else { return }
        let unit = (event.hasPreciseScrollingDeltas ? 1 : 40) / stage.scale
        let dx = Int((-event.scrollingDeltaX * unit).rounded()), dy = Int((-event.scrollingDeltaY * unit).rounded())
        // Device Hub drops them; don't hold the agent off for nothing.
        guard dx != 0 || dy != 0, pid != session?.deviceHub?.pid, session?.blocksUser() != true else { return }
        session?.userActed()
        pointer.hide()
        GUIInput.scroll(at: point, pid: pid, dx: dx, dy: dy, flags: event.cgFlags)
    }

    private func pass(_ event: NSEvent) {
        // macOS would drop it: don't hold the agent off for nothing.
        guard session?.inputLimited != true, let pid = [target, session?.lastPID].compactMap({ $0 }).first(where: mayDrive) else { return }
        // Only a key going down is someone trying; the rest is what is left of one.
        if session?.isRecording == true {
            if event.type == .keyDown { _ = session?.blocksUser() }
            return
        }
        // Keys go to whichever of its windows is the main one.
        if let deviceHub = session?.deviceHub, deviceHub.pid == pid, !deviceHub.takeKeys() { return }
        session?.userActed()
        GUIInput.forward(event, to: pid)
    }

    override func keyDown(with event: NSEvent) {
        pointer.hide()
        pass(event)
    }
    override func keyUp(with event: NSEvent) { pass(event) }
    override func flagsChanged(with event: NSEvent) { if session?.userDriving == true { pass(event) } }

    /// Editing shortcuts go to the app; every other ⌘ key stays Pcode's.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        guard flags == .command && ["a", "c", "v", "x", "z", "s"].contains(key) || flags == [.command, .shift] && key == "z"
        else { return false }
        pass(event)
        return true
    }
}

extension NSEvent {
    fileprivate var cgFlags: CGEventFlags { CGEventFlags(rawValue: UInt64(modifierFlags.rawValue)) }
}

/// The frames behind `GUISandboxSurface`: the session's windows, cropped to them.
@MainActor
final class GUISandboxStream: NSObject, SCStreamOutput, SCStreamDelegate {
    /// The part of the display in the frames, in global points.
    private(set) var crop: CGRect?
    var onFrame: ((IOSurface) -> Void)?
    private var stream: SCStream?
    private var display: CGDirectDisplayID?
    private var scope = GUICaptureScope(pids: [])
    /// An app that only just started may not be listed yet, and a plain process (`npm`)
    /// never will be: look again a few times, not for ever.
    private var missing = false
    private var retries = 0
    /// Bumped by `stop`, so a start still under way knows it isn't wanted.
    private var generation = 0
    /// The one on screen; its memory must not be reused while it is.
    private var shown: CMSampleBuffer?
    private let queue = DispatchQueue(label: "pcode.gui-sandbox.stage", qos: .userInteractive)

    func show(_ crop: CGRect, of bounds: CGRect, id: CGDirectDisplayID, scope: GUICaptureScope) async throws {
        if display != id { stop() }
        guard let stream else { return try await start(crop, of: bounds, id: id, scope: scope) }
        do {
            if scope != self.scope { retries = 0 }
            if scope != self.scope || (missing && retries < 20) {
                let (filter, covered) = try await VirtualDisplayCapture.filter(for: id, scope: scope)
                try await stream.updateContentFilter(filter)
                guard self.stream === stream else { return }
                (self.scope, missing, retries) = (scope, covered != scope, retries + 1)
            }
            if crop != self.crop {
                try await stream.updateConfiguration(Self.configuration(crop, of: bounds, id: id))
                guard self.stream === stream else { return }
                self.crop = crop
            }
        } catch {
            if self.stream === stream { stop() }  // The next look starts a new one.
            throw error
        }
    }

    private func start(_ crop: CGRect, of bounds: CGRect, id: CGDirectDisplayID, scope: GUICaptureScope) async throws {
        let wanted = generation
        let (filter, covered) = try await VirtualDisplayCapture.filter(for: id, scope: scope)
        guard wanted == generation else { return }
        let made = SCStream(filter: filter, configuration: Self.configuration(crop, of: bounds, id: id), delegate: self)
        try made.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        // Before it starts: an idle app sends one frame, which can beat the reply.
        (stream, display, self.crop, self.scope, missing, retries) = (made, id, crop, scope, covered != scope, 0)
        do {
            try await made.startCapture()
        } catch {
            if stream === made { stop() }
            throw error
        }
        // Stopped meanwhile, when there was nothing running to stop yet.
        if stream !== made { try? await made.stopCapture() }
    }

    func stop() {
        generation += 1
        guard let stream else { return }
        (self.stream, display, crop, shown, scope) = (nil, nil, nil, nil, GUICaptureScope(pids: []))
        Task { try? await stream.stopCapture() }
    }

    /// macOS ended it: a permission went, or the display changed.
    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        nonisolated(unsafe) let ended = stream
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.stream === ended else { return }
                self.stop()
            }
        }
    }

    private static func configuration(_ crop: CGRect, of display: CGRect, id: CGDirectDisplayID) -> SCStreamConfiguration {
        let mode = CGDisplayCopyDisplayMode(id)
        let scale = mode.map { CGFloat($0.pixelWidth) / CGFloat(max(1, $0.width)) } ?? 1
        let config = SCStreamConfiguration()
        config.sourceRect = crop.offsetBy(dx: -display.minX, dy: -display.minY)
        config.width = Int(crop.width * scale)
        config.height = Int(crop.height * scale)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.showsCursor = false
        config.queueDepth = 5
        return config
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // An unchanged screen sends buffers with no picture.
        guard type == .screen, let pixels = buffer.imageBuffer,
              let surface = CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue() else { return }
        nonisolated(unsafe) let frame = (buffer, surface as IOSurface)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.stream === stream else { return }
                self.onFrame?(frame.1)
                self.shown = frame.0
            }
        }
    }
}
