import AppKit
import CoreMedia
import ScreenCaptureKit

/// How the part of the virtual display holding a session's windows sits in a view.
struct GUIStageLayout: Equatable {
    /// The part of the display shown, in global points.
    let crop: CGRect
    let view: CGSize

    /// Room for window shadows.
    static let margin: CGFloat = 16

    /// Just the session's windows, so an app fills the view rather than a corner of a desktop.
    static func crop(windows: [CGRect], display: CGRect) -> CGRect? {
        let shown = windows.map { $0.intersection(display) }.filter { !$0.isNull && $0.width > 1 && $0.height > 1 }
        guard let first = shown.first else { return nil }
        return shown.dropFirst().reduce(first) { $0.union($1) }
            .insetBy(dx: -margin, dy: -margin).intersection(display).integral
    }

    var scale: CGFloat {
        guard crop.width > 0, crop.height > 0 else { return 0 }
        // Bigger than life only looks blurry.
        return min(view.width / crop.width, view.height / crop.height, 1)
    }

    /// Where the picture goes, centred, in the view's top-left coordinates.
    var picture: CGRect {
        let size = CGSize(width: crop.width * scale, height: crop.height * scale)
        return CGRect(
            x: ((view.width - size.width) / 2).rounded(), y: ((view.height - size.height) / 2).rounded(),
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

/// A session's sandboxed apps, live: shows their windows and passes the user's mouse and
/// keys to them. Only what the session launched is ever captured or sent input.
@MainActor
final class GUISandboxSurface: NSView, LiveSurface {
    let session: GUISandboxSession
    private let picture = CALayer()
    private let pointer = LiveBrowserPointer()
    private let stream = GUISandboxStream()
    private var watching: Task<Void, Never>?
    /// The app the button went down in; it gets the drag and the release.
    private var pressed: pid_t?
    private var target: pid_t?

    init(session: GUISandboxSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        picture.contentsGravity = .resize
        picture.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(picture)
        layer?.addSublayer(pointer)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("GUI Sandbox apps")
        stream.onFrame = { [weak self] surface in self?.show(surface) }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var stage: GUIStageLayout? { stream.crop.map { GUIStageLayout(crop: $0, view: bounds.size) } }

    private func show(_ surface: IOSurface) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let stage { picture.frame = stage.picture }
        picture.contents = surface
        CATransaction.commit()
        if session.streamProblem != nil { session.streamProblem = nil }
    }

    override func layout() {
        super.layout()
        if let stage { picture.frame = stage.picture }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        watching?.cancel()
        guard window != nil else {
            stream.stop()
            session.onAgentPoint = nil
            return
        }
        session.onAgentPoint = { [weak self] point in
            guard let self, let stage else { return }
            pointer.move(to: stage.local(point), pressed: true)
        }
        // Windows open, move and close whenever the app likes.
        watching = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.follow()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func follow() async {
        guard let id = VirtualDisplay.shared.displayID, let display = VirtualDisplay.shared.bounds, !session.takenOver else {
            stream.stop()
            return
        }
        guard VirtualDisplayCapture.hasScreenRecording else {
            session.streamProblem = "Pcode needs Screen Recording permission to show the app here."
            return
        }
        let pids = Set(session.runningPIDs())
        let windows = GUIGuards.onScreenWindows().filter { pids.contains($0.pid) }.map(\.frame)
        guard let crop = GUIStageLayout.crop(windows: windows, display: display) else { return }
        do {
            try await stream.show(crop, of: display, id: id, pids: pids)
        } catch {
            session.streamProblem = error.localizedDescription
        }
        if window == nil { stream.stop() }  // Hidden while it was starting.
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
        guard !session.takenOver,
              case .success(let pid) = GUIGuards.owner(
                at: point, windows: GUIGuards.onScreenWindows(), allows: { session.allows($0) }) else { return nil }
        return pid
    }

    private func press(_ event: NSEvent, _ button: GUIInput.Button) {
        window?.makeFirstResponder(self)
        guard let point = global(event), let pid = owner(at: point) else { return }
        session.userActed()
        pointer.hide()
        (pressed, target) = (pid, pid)
        GUIInput.pointer(button.events.down, at: point, pid: pid, button: button, clicks: event.clickCount, flags: event.cgFlags)
    }

    private func follow(_ event: NSEvent, _ button: GUIInput.Button, up: Bool) {
        guard let pid = pressed, let stage else { return }
        // Off the picture too: a drag that leaves it still ends somewhere.
        let local = convert(event.locationInWindow, from: nil), shown = stage.picture
        let inside = CGPoint(
            x: min(max(local.x, shown.minX), shown.maxX - 1), y: min(max(local.y, shown.minY), shown.maxY - 1))
        guard let point = stage.global(inside) else { return }
        session.userActed()
        GUIInput.pointer(
            up ? button.events.up : button.events.drag, at: point, pid: pid, button: button,
            clicks: event.clickCount, flags: event.cgFlags)
        if up { pressed = nil }
    }

    override func mouseDown(with event: NSEvent) { press(event, .left) }
    override func mouseDragged(with event: NSEvent) { follow(event, .left, up: false) }
    override func mouseUp(with event: NSEvent) { follow(event, .left, up: true) }
    override func rightMouseDown(with event: NSEvent) { press(event, .right) }
    override func rightMouseDragged(with event: NSEvent) { follow(event, .right, up: false) }
    override func rightMouseUp(with event: NSEvent) { follow(event, .right, up: true) }

    override func mouseMoved(with event: NSEvent) {
        // Hovering is no reason to hold the agent off, and would disturb it mid-action.
        guard session.userDriving, let point = global(event), let target else { return }
        GUIInput.pointer(.mouseMoved, at: point, pid: target, button: .left, clicks: 0, flags: event.cgFlags)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let stage, let point = global(event), let pid = owner(at: point) else { return }
        let unit = (event.hasPreciseScrollingDeltas ? 1 : 40) / stage.scale
        let dx = Int((-event.scrollingDeltaX * unit).rounded()), dy = Int((-event.scrollingDeltaY * unit).rounded())
        guard dx != 0 || dy != 0 else { return }
        session.userActed()
        GUIInput.scroll(at: point, pid: pid, dx: dx, dy: dy)
    }

    private func pass(_ event: NSEvent) {
        guard !session.takenOver, let pid = target ?? session.lastPID, session.allows(pid) else { return }
        session.userActed()
        GUIInput.forward(event, to: pid)
    }

    override func keyDown(with event: NSEvent) { pass(event) }
    override func keyUp(with event: NSEvent) { pass(event) }
    override func flagsChanged(with event: NSEvent) { if session.userDriving { pass(event) } }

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
final class GUISandboxStream: NSObject, SCStreamOutput {
    /// The part of the display in the frames, in global points.
    private(set) var crop: CGRect?
    var onFrame: ((IOSurface) -> Void)?
    private var stream: SCStream?
    private var pids: Set<pid_t> = []
    /// Bumped by `stop`, so a start still under way knows it isn't wanted.
    private var generation = 0
    /// The one on screen; its memory must not be reused while it is.
    private var shown: CMSampleBuffer?
    private let queue = DispatchQueue(label: "pcode.gui-sandbox.stage", qos: .userInteractive)

    func show(_ crop: CGRect, of display: CGRect, id: CGDirectDisplayID, pids: Set<pid_t>) async throws {
        if let stream {
            if pids != self.pids {
                let (filter, covered) = try await VirtualDisplayCapture.filter(for: id, onlyPIDs: pids)
                try await stream.updateContentFilter(filter)
                self.pids = covered  // An app that just started may not be listed yet: try again.
            }
            if crop != self.crop {
                try await stream.updateConfiguration(Self.configuration(crop, of: display, id: id))
                self.crop = crop
            }
            return
        }
        let wanted = generation
        let (filter, covered) = try await VirtualDisplayCapture.filter(for: id, onlyPIDs: pids)
        let made = SCStream(filter: filter, configuration: Self.configuration(crop, of: display, id: id), delegate: nil)
        try made.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await made.startCapture()
        guard wanted == generation else {
            try? await made.stopCapture()
            return
        }
        (stream, self.pids, self.crop) = (made, covered, crop)
    }

    func stop() {
        generation += 1
        guard let stream else { return }
        (self.stream, crop, shown, pids) = (nil, nil, nil, [])
        Task { try? await stream.stopCapture() }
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
