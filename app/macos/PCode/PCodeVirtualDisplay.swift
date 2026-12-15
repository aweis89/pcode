import AppKit
import CoreGraphics

/// Creates and destroys the underlying display. The real one wraps `CGVirtualDisplay`;
/// tests swap in a fake so the lifecycle runs without touching the display arrangement.
protocol PCodeVirtualDisplayBackend: AnyObject {
    /// A new display of `size` points (HiDPI), or a reason it could not be made.
    func create(name: String, size: CGSize) -> Result<(id: CGDirectDisplayID, handle: AnyObject), PCodeVirtualDisplayError>
    /// Move the display so its top-left corner sits at `origin` in global display space.
    func place(_ id: CGDirectDisplayID, at origin: CGPoint)
    /// The other displays' bounds, in global display space (top-left origin, y down).
    func physicalDisplayBounds(excluding id: CGDirectDisplayID?) -> [CGRect]
    /// The display's current bounds in global display space.
    func bounds(of id: CGDirectDisplayID) -> CGRect
}

struct PCodeVirtualDisplayError: Error, Equatable, CustomStringConvertible {
    let description: String
}

/// One off-screen display that agents and tests put windows on, so they never pop up
/// on the user's screens.
///
/// It exists only while someone holds it: `acquire(_:)` makes it on first use and the
/// last `release(_:)` (or app quit) destroys it. Before it goes, every registered
/// rescuer moves its windows back to a real display, so nothing is stranded.
@MainActor
final class PCodeVirtualDisplay {
    static let shared = PCodeVirtualDisplay(backend: PCodeCGVirtualDisplayBackend())

    /// Points, the size agents' coordinates are scaled from (`PCodeVirtualDisplayGeometry`).
    static let size = CGSize(width: 1920, height: 1080)
    static let name = "Pcode GUI Sandbox"

    enum State: Equatable {
        case idle
        case active(CGDirectDisplayID)
        /// Creation failed; retried on the next `acquire`.
        case unavailable(String)
    }

    private(set) var state: State = .idle
    private(set) var holders: Set<String> = []
    private let backend: PCodeVirtualDisplayBackend
    private var handle: AnyObject?
    private var rescuers: [String: (CGDirectDisplayID) -> Void] = [:]
    private var terminateObserver: NSObjectProtocol?

    init(backend: PCodeVirtualDisplayBackend) {
        self.backend = backend
    }

    var displayID: CGDirectDisplayID? {
        if case .active(let id) = state { return id }
        return nil
    }

    var isActive: Bool { displayID != nil }

    /// Bounds in global display space (top-left origin, y down), as `CGEvent` uses.
    var bounds: CGRect? { displayID.map(backend.bounds(of:)) }

    /// The display's `NSScreen`, once AppKit has seen it (after a screen-parameters change).
    var screen: NSScreen? {
        guard let id = displayID else { return nil }
        return NSScreen.screens.first { Self.displayID(of: $0) == id }
    }

    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// The display for `holder`, created on first use.
    @discardableResult
    func acquire(_ holder: String) -> Result<CGDirectDisplayID, PCodeVirtualDisplayError> {
        if let id = displayID {
            holders.insert(holder)
            return .success(id)
        }
        switch backend.create(name: Self.name, size: Self.size) {
        case .failure(let error):
            state = .unavailable(error.description)
            return .failure(error)
        case .success(let made):
            handle = made.handle
            state = .active(made.id)
            holders.insert(holder)
            let others = backend.physicalDisplayBounds(excluding: made.id)
            backend.place(made.id, at: PCodeVirtualDisplayGeometry.diagonalOrigin(beside: others))
            observeTermination()
            return .success(made.id)
        }
    }

    /// `holder` is done; the last one out destroys the display.
    func release(_ holder: String) {
        holders.remove(holder)
        if holders.isEmpty { teardown() }
    }

    /// Called before teardown with the display going away; move windows off it.
    func addRescuer(_ key: String, _ rescue: @escaping (CGDirectDisplayID) -> Void) {
        rescuers[key] = rescue
    }

    func removeRescuer(_ key: String) {
        rescuers.removeValue(forKey: key)
    }

    /// Rescue every window and destroy the display, whoever still holds it.
    func teardown() {
        guard let id = displayID else {
            if case .unavailable = state { state = .idle }
            holders.removeAll()
            return
        }
        for key in rescuers.keys.sorted() { rescuers[key]?(id) }
        holders.removeAll()
        // Dropping the last reference to the `CGVirtualDisplay` removes it.
        handle = nil
        state = .idle
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
        terminateObserver = nil
    }

    /// The system tore the display down under us (its termination handler).
    func displayVanished(_ id: CGDirectDisplayID) {
        guard displayID == id else { return }
        handle = nil
        state = .idle
        holders.removeAll()
    }

    private func observeTermination() {
        guard terminateObserver == nil else { return }
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.teardown() }
        }
    }

    /// Spin the run loop until AppKit lists the display's screen (or `timeout` passes).
    /// AppKit learns of new displays from a screen-parameters notification.
    func waitForScreen(timeout: TimeInterval = 3) -> NSScreen? {
        let deadline = Date().addingTimeInterval(timeout)
        while isActive {
            if let screen { return screen }
            if Date() >= deadline { return nil }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return nil
    }
}

/// The real backend, on the private `CGVirtualDisplay` API.
final class PCodeCGVirtualDisplayBackend: PCodeVirtualDisplayBackend {
    /// Whether this macOS ships the private classes. Checked before every use, so a
    /// release that drops them fails over cleanly rather than crashing.
    static var isSupported: Bool {
        ["CGVirtualDisplay", "CGVirtualDisplayDescriptor", "CGVirtualDisplaySettings", "CGVirtualDisplayMode"]
            .allSatisfy { NSClassFromString($0) != nil }
    }

    func create(name: String, size: CGSize) -> Result<(id: CGDirectDisplayID, handle: AnyObject), PCodeVirtualDisplayError> {
        guard Self.isSupported else {
            return .failure(.init(description: "This macOS has no virtual display support (CGVirtualDisplay)."))
        }
        let width = UInt(size.width), height = UInt(size.height)
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.name = name
        descriptor.queue = DispatchQueue.main
        descriptor.maxPixelsWide = UInt32(width * 2)
        descriptor.maxPixelsHigh = UInt32(height * 2)
        // A 24-inch 16:9 panel, so the system picks a sensible scale.
        descriptor.sizeInMillimeters = CGSize(width: 531, height: 299)
        descriptor.vendorID = 0x5043  // "PC"
        descriptor.productID = 0x4755  // "GU"
        descriptor.serialNum = UInt32(truncatingIfNeeded: getpid())
        descriptor.terminationHandler = { _, display in
            guard let id = display?.displayID else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { PCodeVirtualDisplay.shared.displayVanished(id) }
            }
        }
        guard let display = CGVirtualDisplay(descriptor: descriptor) else {
            return .failure(.init(description: "macOS refused to create the virtual display."))
        }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 1
        settings.modes = [CGVirtualDisplayMode(width: width, height: height, refreshRate: 60)]
        guard display.apply(settings), display.displayID != 0 else {
            return .failure(.init(description: "macOS refused the virtual display's 1920x1080 HiDPI mode."))
        }
        return .success((display.displayID, display))
    }

    func place(_ id: CGDirectDisplayID, at origin: CGPoint) {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        CGConfigureDisplayOrigin(config, id, Int32(origin.x), Int32(origin.y))
        // For this login session only: never saved into the user's arrangement.
        if CGCompleteDisplayConfiguration(config, .forSession) != .success {
            CGCancelDisplayConfiguration(config)
        }
    }

    func physicalDisplayBounds(excluding id: CGDirectDisplayID?) -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).filter { $0 != id }.map(CGDisplayBounds)
    }

    func bounds(of id: CGDirectDisplayID) -> CGRect { CGDisplayBounds(id) }
}
