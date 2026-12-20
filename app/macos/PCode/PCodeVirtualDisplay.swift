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
    /// A Pcode display some process (this one or another) already has online.
    func existingDisplay() -> CGDirectDisplayID?
    /// Whether `id` is still online (an adopted display goes when its owner quits).
    func isOnline(_ id: CGDirectDisplayID) -> Bool
    /// Ask the long-lived Pcode.app to make (or keep) the display; false when it isn't
    /// running, so there's nobody to ask.
    func requestFromProvider() -> Bool
    /// Run `body` holding a lock every Pcode process shares, so two of them never both
    /// find no display and both make one.
    func withCreationLock<T>(_ body: () -> T) -> T
}

struct PCodeVirtualDisplayError: Error, Equatable, CustomStringConvertible {
    let description: String
}

/// One off-screen display that agents and tests put windows on, so they never pop up
/// on the user's screens.
///
/// **Every create or destroy is a monitor hot-plug for the whole machine.** WindowServer
/// sends a synchronous reconfigure to every GUI process (each one that doesn't answer in
/// 250 ms is logged as timed out), ColorSync rebuilds profiles, menu bars and Spaces are
/// re-laid out. In Dec 2026 a test run per agent turn churned the display ~50 times in
/// an afternoon; ColorSync's request rate ratcheted up with every cycle (237/min ->
/// 750/min, 24/min after a reboot) and the machine's UI finally locked up. So:
///
/// - One display per login, not per process: `acquire` adopts a Pcode display any
///   process already has online before making one, and creation is serialised across
///   processes (`withCreationLock`).
/// - A fixed identity (vendor, product, serial), so macOS sees the same monitor every
///   time instead of filing a new one into its saved arrangements.
/// - It outlives its holders by `linger`, so back-to-back sessions and test runs reuse
///   it. `teardown()` (quit, or an explicit stop) still destroys it at once.
/// - Test processes ask the long-lived Pcode.app to own it (`acquire(_:providerWait:)`)
///   so a short-lived process never creates and destroys it.
@MainActor
final class PCodeVirtualDisplay {
    static let shared = PCodeVirtualDisplay(backend: PCodeCGVirtualDisplayBackend(), linger: 30 * 60)

    /// Points, the size agents' coordinates are scaled from (`PCodeVirtualDisplayGeometry`).
    nonisolated static let size = CGSize(width: 1920, height: 1080)
    static let name = "Pcode GUI Sandbox"
    nonisolated static let vendorID: UInt32 = 0x5043  // "PC"
    nonisolated static let productID: UInt32 = 0x4755  // "GU"
    /// Fixed, never the PID: a new serial is a new monitor to macOS.
    nonisolated static let serialNumber: UInt32 = 1

    enum State: Equatable {
        case idle
        case active(CGDirectDisplayID)
        /// Creation failed; retried on the next `acquire`.
        case unavailable(String)
    }

    private(set) var state: State = .idle
    private(set) var holders: Set<String> = []
    private let backend: PCodeVirtualDisplayBackend
    private let linger: TimeInterval
    /// Non-nil while this process owns the display; nil when it adopted another's.
    private var handle: AnyObject?
    private var rescuers: [String: (CGDirectDisplayID) -> Void] = [:]
    private var terminateObserver: NSObjectProtocol?
    private var screensObserver: NSObjectProtocol?
    private var lingerTimer: Timer?
    private var renewTimer: Timer?

    init(backend: PCodeVirtualDisplayBackend, linger: TimeInterval = 0) {
        self.backend = backend
        self.linger = linger
    }

    var displayID: CGDirectDisplayID? {
        if case .active(let id) = state { return id }
        return nil
    }

    var isActive: Bool { displayID != nil }

    /// Whether this process made the display (and so destroys it), rather than adopting
    /// one another process owns.
    var ownsDisplay: Bool { isActive && handle != nil }

    /// Holders all left and the display is waiting out `linger` before it goes.
    var isLingering: Bool { lingerTimer != nil }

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

    /// The display for `holder`: the one already up (here or in another Pcode process),
    /// or a new one.
    ///
    /// `providerWait` > 0 (test processes) first asks the long-lived Pcode.app to make it
    /// and waits that long for it to appear, spinning the run loop; a short-lived process
    /// only creates its own when Pcode.app isn't running or doesn't answer.
    @discardableResult
    func acquire(_ holder: String, providerWait: TimeInterval = 0) -> Result<CGDirectDisplayID, PCodeVirtualDisplayError> {
        if let id = displayID {
            cancelLinger()
            holders.insert(holder)
            return .success(id)
        }
        if let id = backend.existingDisplay() {
            adopt(id, holder: holder)
            return .success(id)
        }
        if providerWait > 0, backend.requestFromProvider(), let id = waitForExisting(timeout: providerWait) {
            // The provider lists the display before it has placed it; its lock is held
            // until it has, so wait that out rather than read pre-move geometry.
            backend.withCreationLock {}
            adopt(id, holder: holder)
            return .success(id)
        }
        return backend.withCreationLock {
            // Another process may have made it while we waited for the lock.
            if let id = backend.existingDisplay() {
                adopt(id, holder: holder)
                return .success(id)
            }
            return create(holder: holder)
        }
    }

    private func create(holder: String) -> Result<CGDirectDisplayID, PCodeVirtualDisplayError> {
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

    private func adopt(_ id: CGDirectDisplayID, holder: String) {
        handle = nil
        state = .active(id)
        holders.insert(holder)
        observeScreens()
        startRenewing()
    }

    /// The owner only counts its own holders, so while this process uses an adopted
    /// display it keeps renewing the owner's linger (a no-op when the owner is not the
    /// provider app).
    private func startRenewing() {
        guard renewTimer == nil, linger > 0 else { return }
        let timer = Timer(timeInterval: min(linger / 3, 5 * 60), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive, !self.ownsDisplay, !self.holders.isEmpty else { return }
                _ = self.backend.requestFromProvider()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        renewTimer = timer
    }

    private func stopRenewing() {
        renewTimer?.invalidate()
        renewTimer = nil
    }

    /// `holder` is done. When the last one leaves, an owned display waits out `linger`
    /// before it goes (so the next session or test run reuses it); an adopted one is just
    /// forgotten, since its owner decides when it goes.
    func release(_ holder: String) {
        holders.remove(holder)
        guard holders.isEmpty else { return }
        guard ownsDisplay else {
            forget()
            return
        }
        if linger <= 0 {
            teardown()
        } else if lingerTimer == nil {
            let timer = Timer(timeInterval: linger, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.lingerExpired() }
            }
            RunLoop.main.add(timer, forMode: .common)
            lingerTimer = timer
        }
    }

    /// Keep (or make) the display for `linger` more, without holding it: Pcode.app's
    /// answer to a test process's `requestFromProvider`.
    func lease() {
        guard case .success = acquire("lease") else { return }
        release("lease")
    }

    /// The linger ran out with nobody back: destroy it.
    func lingerExpired() {
        lingerTimer = nil
        if holders.isEmpty { teardown() }
    }

    private func cancelLinger() {
        lingerTimer?.invalidate()
        lingerTimer = nil
    }

    /// Called before teardown with the display going away; move windows off it.
    func addRescuer(_ key: String, _ rescue: @escaping (CGDirectDisplayID) -> Void) {
        rescuers[key] = rescue
    }

    func removeRescuer(_ key: String) {
        rescuers.removeValue(forKey: key)
    }

    /// Rescue every window and destroy the display (or drop an adopted one), whoever
    /// still holds it.
    func teardown() {
        cancelLinger()
        guard let id = displayID else {
            if case .unavailable = state { state = .idle }
            holders.removeAll()
            return
        }
        guard handle != nil else {
            forget()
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

    /// Stop using an adopted display without touching it.
    private func forget(keepingHolders: Bool = false) {
        cancelLinger()
        stopRenewing()
        handle = nil
        state = .idle
        if !keepingHolders { holders.removeAll() }
        if let screensObserver { NotificationCenter.default.removeObserver(screensObserver) }
        screensObserver = nil
    }

    /// The system tore the display down under us (its termination handler), or the
    /// process we adopted it from let it go.
    ///
    /// Holders stay: they still have windows to place, and the next `acquire` (any of
    /// them) brings a display back for all of them, so one session's release can't take
    /// it from another that is still using it.
    func displayVanished(_ id: CGDirectDisplayID) {
        guard displayID == id else { return }
        forget(keepingHolders: true)
    }

    private func observeTermination() {
        guard terminateObserver == nil else { return }
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.teardown() }
        }
    }

    /// An adopted display can vanish whenever its owner quits; notice on the next
    /// screen change rather than asking WindowServer on every read.
    private func observeScreens() {
        guard screensObserver == nil else { return }
        screensObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let id = self.displayID, self.handle == nil, !self.backend.isOnline(id) else { return }
                self.displayVanished(id)
            }
        }
    }

    /// Spin the run loop until a Pcode display is online (or `timeout` passes).
    private func waitForExisting(timeout: TimeInterval) -> CGDirectDisplayID? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let id = backend.existingDisplay() { return id }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return backend.existingDisplay()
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

/// Pcode.app's side of `requestFromProvider`: test processes post a distributed
/// notification and the production app makes (or keeps) the display, so it lives as
/// long as the app rather than one test run.
@MainActor
enum PCodeVirtualDisplayProvider {
    nonisolated static let requestName = Notification.Name("com.pcode.virtualDisplay.request")
    private static var observer: NSObjectProtocol?

    /// Only the installed production app answers: isolated test apps and test hosts are
    /// short-lived, which is exactly what this avoids.
    static var isProvider: Bool {
        Bundle.main.bundleIdentifier == PCodeOpenURLServer.productionBundleID
            && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    }

    static func install() {
        guard observer == nil, isProvider else { return }
        observer = DistributedNotificationCenter.default().addObserver(
            forName: requestName, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { PCodeVirtualDisplay.shared.lease() }
        }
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
        descriptor.vendorID = PCodeVirtualDisplay.vendorID
        descriptor.productID = PCodeVirtualDisplay.productID
        descriptor.serialNum = PCodeVirtualDisplay.serialNumber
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

    private func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private static func isPcodeDisplay(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == PCodeVirtualDisplay.vendorID
            && CGDisplayModelNumber(id) == PCodeVirtualDisplay.productID
    }

    func physicalDisplayBounds(excluding id: CGDirectDisplayID?) -> [CGRect] {
        activeDisplays().filter { $0 != id && !Self.isPcodeDisplay($0) }.map(CGDisplayBounds)
    }

    func bounds(of id: CGDirectDisplayID) -> CGRect { CGDisplayBounds(id) }

    func existingDisplay() -> CGDirectDisplayID? {
        guard Self.isSupported else { return nil }
        return activeDisplays().first(where: Self.isPcodeDisplay)
    }

    func isOnline(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayIsOnline(id) != 0 && Self.isPcodeDisplay(id)
    }

    func requestFromProvider() -> Bool {
        let production = PCodeOpenURLServer.productionBundleID
        guard Bundle.main.bundleIdentifier != production,
              !NSRunningApplication.runningApplications(withBundleIdentifier: production).isEmpty
        else { return false }
        // Delivered even while Pcode.app is in the background.
        DistributedNotificationCenter.default().postNotificationName(
            PCodeVirtualDisplayProvider.requestName, object: nil, userInfo: nil, deliverImmediately: true)
        return true
    }

    /// A per-user lock file (`flock`); held only across the check-and-create and released
    /// if the process dies. Never waited on for more than `timeout`: this runs on the
    /// main thread, and a holder stuck in a debugger (or in a WindowServer reconfigure
    /// that is itself waiting on this app) must not freeze it. Past the deadline the body
    /// runs unlocked, which at worst risks a second display.
    func withCreationLock<T>(_ body: () -> T) -> T {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-virtual-display.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return body() }
        defer { close(fd) }
        let deadline = Date().addingTimeInterval(2)
        var locked = flock(fd, LOCK_EX | LOCK_NB) == 0
        while !locked, Date() < deadline {
            usleep(20_000)
            locked = flock(fd, LOCK_EX | LOCK_NB) == 0
        }
        defer { if locked { flock(fd, LOCK_UN) } }
        return body()
    }
}
