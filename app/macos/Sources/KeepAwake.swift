import AppKit
import Combine
import Foundation
import IOKit.ps
import IOKit.pwr_mgt

/// Low-level power assertion backend (abstracted so unit tests don't touch macOS power state).
protocol SleepAssertionBackend: AnyObject {
    /// Hold an idle-system-sleep assertion with `reason`. Returns `nil` on success or a
    /// human-readable error message on failure.
    func acquire(reason: String) -> String?
    /// Release any held assertion.
    func release()
}

/// Real IOKit idle-system-sleep assertion backend.
///
/// Uses `kIOPMAssertionTypePreventUserIdleSystemSleep` so the CPU and network stay awake
/// while the display is still free to dim and lock. Pairs it with a `ProcessInfo` App Nap
/// exemption (`.userInitiatedAllowingIdleSystemSleep`) so host-watcher and composer callbacks
/// aren't throttled while the screen is off.
final class IOKitSleepAssertionBackend: SleepAssertionBackend {
    private var assertionID: IOPMAssertionID?
    private var activeReason: String?
    private var activityToken: NSObjectProtocol?

    deinit {
        release()
    }

    func acquire(reason: String) -> String? {
        if let id = assertionID {
            if activeReason != reason {
                let updateStatus = IOPMAssertionSetProperty(
                    id,
                    kIOPMAssertionNameKey as CFString,
                    reason as CFString
                )
                if updateStatus == kIOReturnSuccess {
                    let nextToken = ProcessInfo.processInfo.beginActivity(
                        options: .userInitiatedAllowingIdleSystemSleep,
                        reason: reason
                    )
                    if let oldToken = activityToken {
                        ProcessInfo.processInfo.endActivity(oldToken)
                    }
                    activityToken = nextToken
                    activeReason = reason
                    return nil
                }
                // Assertion was invalidated (e.g. powerd restarted): drop it and recreate below.
                release()
            } else {
                return nil
            }
        }

        var newID: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &newID
        )
        guard status == kIOReturnSuccess else {
            return "Could not prevent idle sleep (IOKit error \(status))."
        }
        assertionID = newID
        activeReason = reason
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: reason
        )
        return nil
    }

    func release() {
        if let id = assertionID {
            IOPMAssertionRelease(id)
            assertionID = nil
            activeReason = nil
        }
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }
}

/// Observes macOS AC/battery power-source transitions.
@MainActor
protocol PowerSourceMonitor: AnyObject {
    @discardableResult
    func start(onChange: @escaping @MainActor () -> Void) -> Bool
    func stop()
}

/// Real IOKit run-loop monitor for AC/battery transitions.
@MainActor
final class IOKitPowerSourceMonitor: PowerSourceMonitor {
    private var runLoopSource: CFRunLoopSource?
    private var onChange: (@MainActor () -> Void)?

    private static let powerSourceCallback: IOPowerSourceCallbackType = { context in
        guard let context else { return }
        let monitor = Unmanaged<IOKitPowerSourceMonitor>.fromOpaque(context).takeUnretainedValue()
        MainActor.assumeIsolated {
            monitor.onChange?()
        }
    }

    deinit {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
    }

    @discardableResult
    func start(onChange: @escaping @MainActor () -> Void) -> Bool {
        stop()
        self.onChange = onChange
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource(Self.powerSourceCallback, context)?
            .takeRetainedValue() else {
            self.onChange = nil
            return false
        }
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return true
    }

    func stop() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
            runLoopSource = nil
        }
        onChange = nil
    }
}

/// Settings > Keep Awake: prevents macOS idle system sleep (without keeping the display on)
/// either while any Pcode session is actively working or whenever Pcode.app is open.
@MainActor
final class KeepAwake: ObservableObject {
    enum Mode: String, CaseIterable, Identifiable {
        case off
        case whileWorking
        case always

        var id: String { rawValue }

        var label: String {
            switch self {
            case .off: return "Off"
            case .whileWorking: return "While Working"
            case .always: return "Always"
            }
        }
    }

    static let shared = KeepAwake()
    static let modeDefaultsKey = "PCodeKeepAwakeMode"
    static let onlyOnACPowerDefaultsKey = "PCodeKeepAwakeOnlyOnACPower"

    static func savedMode(_ defaults: UserDefaults) -> Mode {
        defaults.string(forKey: modeDefaultsKey).flatMap(Mode.init) ?? .whileWorking
    }

    /// A mode chosen while this was off by default keeps working on battery.
    static func savedOnlyOnACPower(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: onlyOnACPowerDefaultsKey) as? Bool ?? (defaults.object(forKey: modeDefaultsKey) == nil)
    }

    @Published var mode: Mode {
        didSet {
            guard mode != oldValue else { return }
            defaults.set(mode.rawValue, forKey: Self.modeDefaultsKey)
            // Its default depends on whether a mode was ever saved (`init`).
            defaults.set(onlyOnACPower, forKey: Self.onlyOnACPowerDefaultsKey)
            reconcile()
        }
    }

    @Published var onlyOnACPower: Bool {
        didSet {
            guard onlyOnACPower != oldValue else { return }
            defaults.set(onlyOnACPower, forKey: Self.onlyOnACPowerDefaultsKey)
            reconcile()
        }
    }

    /// Whether the Mac is currently drawing AC power (always true on desktop Macs without a battery/UPS).
    @Published private(set) var isOnACPower: Bool

    /// Whether an idle-system-sleep assertion is currently held.
    @Published private(set) var isAsserting: Bool = false

    /// Why Keep Awake could not acquire a power assertion, if it failed.
    @Published private(set) var problem: String?

    private let defaults: UserDefaults
    private let backend: SleepAssertionBackend
    private let powerMonitor: PowerSourceMonitor
    private let isOnACPowerReader: () -> Bool

    private var hasWorkingHosts = false
    private var hasWorkspaceWorking = false
    private var activeReason: String?
    private var isMonitoringPower = false
    private var started = false
    private var terminated = false
    private var hostWatcherSubscription: AnyCancellable?
    private var terminationObserver: NSObjectProtocol?

    deinit {
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var hasWorkingSessions: Bool {
        hasWorkingHosts || hasWorkspaceWorking
    }

    var isPausedForBattery: Bool {
        mode != .off && onlyOnACPower && !isOnACPower
    }

    var statusCaption: String {
        if let problem { return problem }
        switch mode {
        case .off:
            return "Let macOS sleep normally when idle."
        case .whileWorking:
            if isPausedForBattery {
                return "Paused on battery. Prevents idle sleep while sessions work on AC power."
            }
            if isAsserting {
                return "Active: preventing idle sleep while sessions work. Display can still dim and lock."
            }
            return "Prevents idle sleep while any session is working. Display can still dim and lock."
        case .always:
            if isPausedForBattery {
                return "Paused on battery. Prevents idle sleep while Pcode is open on AC power."
            }
            if isAsserting {
                return "Active: preventing idle sleep while Pcode is open. Display can still dim and lock."
            }
            return "Prevents idle sleep while Pcode is open. Display can still dim and lock."
        }
    }

    init(
        defaults: UserDefaults = .standard,
        backend: SleepAssertionBackend = IOKitSleepAssertionBackend(),
        powerMonitor: PowerSourceMonitor? = nil,
        isOnACPowerReader: @escaping () -> Bool = KeepAwake.currentIsOnACPower
    ) {
        self.defaults = defaults
        self.backend = backend
        self.powerMonitor = powerMonitor ?? IOKitPowerSourceMonitor()
        self.isOnACPowerReader = isOnACPowerReader
        self.mode = Self.savedMode(defaults)
        self.onlyOnACPower = Self.savedOnlyOnACPower(defaults)
        self.isOnACPower = isOnACPowerReader()
    }

    /// Wire live host statuses and app termination cleanup. Idempotent.
    func start() {
        guard !terminated else { return }
        guard !started else {
            apply()
            return
        }
        started = true
        setHostStatuses(HostWatcher.shared.statuses)
        hostWatcherSubscription = HostWatcher.shared.$statuses
            .receive(on: DispatchQueue.main)
            .sink { [weak self] statuses in
                self?.setHostStatuses(statuses)
            }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.terminate()
            }
        }
        apply()
    }

    /// Permanently tear down on app exit so late teardown callbacks cannot re-acquire assertions.
    func terminate() {
        terminated = true
        stop()
    }

    /// Reconcile the sleep assertion and power-source monitor to match current settings and activity.
    func apply() {
        reconcile()
    }

    /// Release any held assertion and detach system observers.
    func stop() {
        started = false
        hasWorkingHosts = false
        hasWorkspaceWorking = false
        hostWatcherSubscription?.cancel()
        hostWatcherSubscription = nil
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
            terminationObserver = nil
        }
        stopPowerMonitoring()
        if isAsserting {
            backend.release()
            isAsserting = false
            activeReason = nil
        }
        problem = nil
    }

    func setHostStatuses(_ statuses: [String: HostStatus]) {
        let working = Self.hostsHaveWorkingSession(statuses)
        guard working != hasWorkingHosts else { return }
        hasWorkingHosts = working
        reconcile()
    }

    func setWorkspaceWorking(_ working: Bool) {
        guard working != hasWorkspaceWorking else { return }
        hasWorkspaceWorking = working
        reconcile()
    }

    func refreshPowerSource() {
        let onAC = isOnACPowerReader()
        if onAC != isOnACPower {
            isOnACPower = onAC
        }
        reconcile()
    }

    static func hostsHaveWorkingSession(_ statuses: [String: HostStatus]) -> Bool {
        statuses.values.contains { $0.isWorking && !$0.waitingForUser }
    }

    static func shouldAssert(
        mode: Mode,
        onlyOnACPower: Bool,
        isOnACPower: Bool,
        hasWorkingSessions: Bool
    ) -> Bool {
        if onlyOnACPower && !isOnACPower { return false }
        switch mode {
        case .off: return false
        case .whileWorking: return hasWorkingSessions
        case .always: return true
        }
    }

    static func assertionReason(for mode: Mode) -> String {
        switch mode {
        case .off: return ""
        case .whileWorking: return "Pcode sessions are working"
        case .always: return "Pcode Keep Awake is enabled"
        }
    }

    static func currentIsOnACPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return true
        }
        // `IOPSGetProvidingPowerSourceType` follows the Core Foundation Get rule (unowned).
        guard let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String? else {
            return true
        }
        return type == kIOPMACPowerKey
    }

    private func reconcile() {
        guard !terminated else { return }
        if mode != .off && onlyOnACPower {
            startPowerMonitoringIfNeeded()
        } else {
            stopPowerMonitoring()
        }

        let want = Self.shouldAssert(
            mode: mode,
            onlyOnACPower: onlyOnACPower,
            isOnACPower: isOnACPower,
            hasWorkingSessions: hasWorkingSessions
        )

        if want {
            let reason = Self.assertionReason(for: mode)
            if !isAsserting || activeReason != reason {
                if let error = backend.acquire(reason: reason) {
                    problem = error
                } else {
                    problem = nil
                    isAsserting = true
                    activeReason = reason
                }
            }
        } else {
            if isAsserting {
                backend.release()
                isAsserting = false
                activeReason = nil
            }
            problem = nil
        }
    }

    private func startPowerMonitoringIfNeeded() {
        guard !isMonitoringPower else { return }
        let onAC = isOnACPowerReader()
        if onAC != isOnACPower {
            isOnACPower = onAC
        }
        isMonitoringPower = powerMonitor.start { [weak self] in
            self?.refreshPowerSource()
        }
    }

    private func stopPowerMonitoring() {
        guard isMonitoringPower else { return }
        isMonitoringPower = false
        powerMonitor.stop()
    }
}
