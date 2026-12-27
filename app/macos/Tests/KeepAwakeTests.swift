import Foundation
import Testing

// The test target's concurrency checking sees the module's @MainActor
// callback types as @Sendable, which the module itself does not.
@preconcurrency @testable import Pcode

@MainActor
struct KeepAwakeTests {
    private final class MockBackend: SleepAssertionBackend {
        var acquiredReasons: [String] = []
        var releaseCount = 0
        var nextError: String?

        func acquire(reason: String) -> String? {
            if let error = nextError {
                return error
            }
            acquiredReasons.append(reason)
            return nil
        }

        func release() {
            releaseCount += 1
        }
    }

    @MainActor
    private final class MockPowerMonitor: PowerSourceMonitor {
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private(set) var isRunning = false
        var startShouldSucceed = true
        private var handler: (@MainActor () -> Void)?

        @discardableResult
        func start(onChange: @escaping @MainActor () -> Void) -> Bool {
            startCount += 1
            guard startShouldSucceed else {
                isRunning = false
                handler = nil
                return false
            }
            isRunning = true
            handler = onChange
            return true
        }

        func stop() {
            stopCount += 1
            isRunning = false
            handler = nil
        }

        func triggerPowerChange() {
            handler?()
        }
    }

    private func makeHost(
        id: String = "h1",
        sessionID: String = "s1",
        state: String,
        waitingForUser: Bool = false
    ) -> HostStatus {
        HostStatus(
            hostID: id,
            pid: 1234,
            sessionID: sessionID,
            state: state,
            title: "Session",
            outcome: "",
            turns: 1,
            unseen: false,
            updated: 1,
            waitingForUser: waitingForUser
        )
    }

    @Test func shouldAssertTruthTable() {
        #expect(!KeepAwake.shouldAssert(mode: .off, onlyOnACPower: false, isOnACPower: true, hasWorkingSessions: true))
        #expect(!KeepAwake.shouldAssert(mode: .whileWorking, onlyOnACPower: false, isOnACPower: true, hasWorkingSessions: false))
        #expect(KeepAwake.shouldAssert(mode: .whileWorking, onlyOnACPower: false, isOnACPower: false, hasWorkingSessions: true))
        #expect(!KeepAwake.shouldAssert(mode: .whileWorking, onlyOnACPower: true, isOnACPower: false, hasWorkingSessions: true))
        #expect(KeepAwake.shouldAssert(mode: .whileWorking, onlyOnACPower: true, isOnACPower: true, hasWorkingSessions: true))
        #expect(KeepAwake.shouldAssert(mode: .always, onlyOnACPower: false, isOnACPower: false, hasWorkingSessions: false))
        #expect(!KeepAwake.shouldAssert(mode: .always, onlyOnACPower: true, isOnACPower: false, hasWorkingSessions: true))
        #expect(KeepAwake.shouldAssert(mode: .always, onlyOnACPower: true, isOnACPower: true, hasWorkingSessions: false))
    }

    @Test func hostsHaveWorkingSessionIgnoresIdleAndWaitingForUser() {
        #expect(!KeepAwake.hostsHaveWorkingSession([:]))
        #expect(!KeepAwake.hostsHaveWorkingSession(["s1": makeHost(state: "idle")]))
        #expect(!KeepAwake.hostsHaveWorkingSession(["s1": makeHost(state: "starting")]))
        #expect(!KeepAwake.hostsHaveWorkingSession(["s1": makeHost(state: "working", waitingForUser: true)]))
        #expect(KeepAwake.hostsHaveWorkingSession([
            "s1": makeHost(id: "h1", sessionID: "s1", state: "working", waitingForUser: true),
            "s2": makeHost(id: "h2", sessionID: "s2", state: "working", waitingForUser: false),
        ]))
    }

    @Test func defaultsPersistenceAndRestoreOnApply() {
        let scratch = ScratchDefaults("keep-awake-persist")
        defer { scratch.remove() }

        let backend1 = MockBackend()
        let monitor1 = MockPowerMonitor()
        let first = KeepAwake(
            defaults: scratch.defaults,
            backend: backend1,
            powerMonitor: monitor1,
            isOnACPowerReader: { true }
        )
        #expect(first.mode == .whileWorking)
        #expect(first.onlyOnACPower)
        #expect(!first.isAsserting)

        first.mode = .always
        #expect(first.isAsserting)
        #expect(monitor1.isRunning)

        // Fresh instance loads persisted preferences and asserts once `apply()` runs.
        let backend2 = MockBackend()
        let monitor2 = MockPowerMonitor()
        let restored = KeepAwake(
            defaults: scratch.defaults,
            backend: backend2,
            powerMonitor: monitor2,
            isOnACPowerReader: { true }
        )
        #expect(restored.mode == .always)
        #expect(restored.onlyOnACPower)
        #expect(!restored.isAsserting)

        restored.apply()
        #expect(restored.isAsserting)
        #expect(backend2.acquiredReasons == [KeepAwake.assertionReason(for: .always)])
        #expect(monitor2.isRunning)
    }

    @Test func aModeChosenEarlierStillRunsOnBattery() {
        let scratch = ScratchDefaults("keep-awake-battery")
        defer { scratch.remove() }
        scratch.defaults.set("whileWorking", forKey: KeepAwake.modeDefaultsKey)
        let manager = KeepAwake(
            defaults: scratch.defaults, backend: MockBackend(), powerMonitor: MockPowerMonitor(),
            isOnACPowerReader: { false })
        #expect(!manager.onlyOnACPower)
    }

    @Test func whileWorkingTracksHostsAndWorkspaceActivity() {
        let scratch = ScratchDefaults("keep-awake-working")
        defer { scratch.remove() }

        let backend = MockBackend()
        let monitor = MockPowerMonitor()
        let manager = KeepAwake(
            defaults: scratch.defaults,
            backend: backend,
            powerMonitor: monitor,
            isOnACPowerReader: { true }
        )
        manager.mode = .whileWorking
        #expect(!manager.isAsserting)
        #expect(backend.acquiredReasons.isEmpty)

        // Host starts working -> acquires assertion.
        manager.setHostStatuses(["s1": makeHost(state: "working")])
        #expect(manager.isAsserting)
        #expect(backend.acquiredReasons == [KeepAwake.assertionReason(for: .whileWorking)])

        // Workspace also reports working -> no duplicate acquire.
        manager.setWorkspaceWorking(true)
        #expect(backend.acquiredReasons.count == 1)

        // Host finishes, workspace still working (e.g. Conductor or terminal pane) -> stays asserted.
        manager.setHostStatuses(["s1": makeHost(state: "idle")])
        #expect(manager.isAsserting)
        #expect(backend.releaseCount == 0)

        // Workspace finishes -> releases assertion.
        manager.setWorkspaceWorking(false)
        #expect(!manager.isAsserting)
        #expect(backend.releaseCount == 1)
    }

    @Test func onlyOnACPowerPausesOnBatteryAndStopsMonitorWhenUnused() {
        let scratch = ScratchDefaults("keep-awake-power")
        defer { scratch.remove() }

        var onAC = true
        let backend = MockBackend()
        let monitor = MockPowerMonitor()
        let manager = KeepAwake(
            defaults: scratch.defaults,
            backend: backend,
            powerMonitor: monitor,
            isOnACPowerReader: { onAC }
        )

        manager.onlyOnACPower = false
        manager.mode = .always
        #expect(manager.isAsserting)
        #expect(!monitor.isRunning)

        // Enable AC-only while plugged in -> monitor starts, assertion stays held.
        manager.onlyOnACPower = true
        #expect(monitor.isRunning)
        #expect(manager.isAsserting)
        #expect(!manager.isPausedForBattery)

        // Unplug charger -> monitor notifies, assertion releases, caption reflects pause.
        onAC = false
        monitor.triggerPowerChange()
        #expect(!manager.isAsserting)
        #expect(manager.isPausedForBattery)
        #expect(manager.statusCaption.contains("Paused on battery"))
        #expect(backend.releaseCount == 1)

        // Plug back in -> assertion re-acquires.
        onAC = true
        monitor.triggerPowerChange()
        #expect(manager.isAsserting)
        #expect(!manager.isPausedForBattery)
        #expect(backend.acquiredReasons.count == 2)

        // Switching mode to Off stops the power monitor and releases the assertion.
        manager.mode = .off
        #expect(!monitor.isRunning)
        #expect(!manager.isAsserting)
        #expect(backend.releaseCount == 2)
    }

    @Test func switchingModeUpdatesAssertionReasonAndStopReleases() {
        let scratch = ScratchDefaults("keep-awake-switch")
        defer { scratch.remove() }

        let backend = MockBackend()
        let monitor = MockPowerMonitor()
        let manager = KeepAwake(
            defaults: scratch.defaults,
            backend: backend,
            powerMonitor: monitor,
            isOnACPowerReader: { true }
        )
        manager.setWorkspaceWorking(true)
        manager.mode = .whileWorking
        #expect(backend.acquiredReasons == [KeepAwake.assertionReason(for: .whileWorking)])

        manager.mode = .always
        #expect(manager.isAsserting)
        #expect(backend.acquiredReasons == [
            KeepAwake.assertionReason(for: .whileWorking),
            KeepAwake.assertionReason(for: .always),
        ])
        #expect(backend.releaseCount == 0)

        manager.stop()
        #expect(!manager.isAsserting)
        #expect(backend.releaseCount == 1)
    }

    @Test func backendFailureSurfacesProblemAndRecovers() {
        let scratch = ScratchDefaults("keep-awake-error")
        defer { scratch.remove() }

        let backend = MockBackend()
        backend.nextError = "IOKit denied"
        let monitor = MockPowerMonitor()
        let manager = KeepAwake(
            defaults: scratch.defaults,
            backend: backend,
            powerMonitor: monitor,
            isOnACPowerReader: { true }
        )

        manager.mode = .always
        #expect(!manager.isAsserting)
        #expect(manager.problem == "IOKit denied")
        #expect(manager.statusCaption == "IOKit denied")

        // Turning off clears the error cleanly.
        manager.mode = .off
        #expect(manager.problem == nil)

        // Error recurs while enabled, then clears when backend recovers.
        manager.mode = .always
        #expect(manager.problem == "IOKit denied")
        backend.nextError = nil
        manager.apply()
        #expect(manager.isAsserting)
        #expect(manager.problem == nil)
    }

    @Test func corruptedDefaultsFallBackToTheDefault() {
        let scratch = ScratchDefaults("keep-awake-corrupt")
        defer { scratch.remove() }

        scratch.defaults.set("not-a-valid-mode", forKey: KeepAwake.modeDefaultsKey)
        let manager = KeepAwake(
            defaults: scratch.defaults,
            backend: MockBackend(),
            powerMonitor: MockPowerMonitor(),
            isOnACPowerReader: { true }
        )
        #expect(manager.mode == .whileWorking)
    }

    @Test func stalePowerStateRefreshesWhenEnablingOnlyOnACPower() {
        let scratch = ScratchDefaults("keep-awake-stale-ac")
        defer { scratch.remove() }

        var onAC = true
        let backend = MockBackend()
        let monitor = MockPowerMonitor()
        let manager = KeepAwake(
            defaults: scratch.defaults,
            backend: backend,
            powerMonitor: monitor,
            isOnACPowerReader: { onAC }
        )

        manager.onlyOnACPower = false
        manager.mode = .always
        #expect(manager.isAsserting)
        #expect(!monitor.isRunning)

        // User unplugs while monitor is inactive, then enables "Only while plugged in".
        onAC = false
        manager.onlyOnACPower = true
        #expect(!manager.isOnACPower)
        #expect(!manager.isAsserting)
        #expect(manager.isPausedForBattery)
        #expect(backend.releaseCount == 1)
        #expect(monitor.isRunning)
    }

    @Test func powerMonitorFailureRetriesOnNextReconcile() {
        let scratch = ScratchDefaults("keep-awake-monitor-retry")
        defer { scratch.remove() }

        let monitor = MockPowerMonitor()
        monitor.startShouldSucceed = false
        let manager = KeepAwake(
            defaults: scratch.defaults,
            backend: MockBackend(),
            powerMonitor: monitor,
            isOnACPowerReader: { true }
        )
        manager.mode = .always
        manager.onlyOnACPower = true
        #expect(!monitor.isRunning)
        #expect(monitor.startCount == 1)

        monitor.startShouldSucceed = true
        manager.apply()
        #expect(monitor.isRunning)
        #expect(monitor.startCount == 2)
    }

    @Test func terminatePreventsLateReacquisition() {
        let scratch = ScratchDefaults("keep-awake-terminate")
        defer { scratch.remove() }

        let backend = MockBackend()
        let monitor = MockPowerMonitor()
        let manager = KeepAwake(
            defaults: scratch.defaults,
            backend: backend,
            powerMonitor: monitor,
            isOnACPowerReader: { true }
        )
        manager.mode = .always
        manager.onlyOnACPower = true
        manager.setWorkspaceWorking(true)
        #expect(manager.isAsserting)
        #expect(monitor.isRunning)

        manager.terminate()
        #expect(!manager.isAsserting)
        #expect(!monitor.isRunning)
        #expect(backend.releaseCount == 1)

        // Late teardown callbacks after `terminate()` must not re-acquire or restart monitoring.
        manager.setWorkspaceWorking(false)
        manager.setWorkspaceWorking(true)
        manager.apply()
        #expect(!manager.isAsserting)
        #expect(!monitor.isRunning)
        #expect(backend.acquiredReasons.count == 1)
    }

    @Test func realIOKitBackendAndPowerMonitorSmokeTest() {
        let backend = IOKitSleepAssertionBackend()
        #expect(backend.acquire(reason: "PcodeKeepAwakeTests smoke check") == nil)
        #expect(backend.acquire(reason: "PcodeKeepAwakeTests updated reason") == nil)
        backend.release()
        _ = KeepAwake.currentIsOnACPower()

        let monitor = IOKitPowerSourceMonitor()
        #expect(monitor.start(onChange: {}))
        #expect(monitor.start(onChange: {}))
        monitor.stop()
        monitor.stop()
    }
}
