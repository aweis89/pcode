import Foundation
import Testing

@testable import Ghostty

@MainActor
struct PCodeKeepAwakeTests {
    private final class MockBackend: PCodeSleepAssertionBackend {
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
    private final class MockPowerMonitor: PCodePowerSourceMonitor {
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private(set) var isRunning = false
        private var handler: (@MainActor () -> Void)?

        func start(onChange: @escaping @MainActor () -> Void) {
            startCount += 1
            isRunning = true
            handler = onChange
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
    ) -> PCodeHostStatus {
        PCodeHostStatus(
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
        #expect(!PCodeKeepAwake.shouldAssert(mode: .off, onlyOnACPower: false, isOnACPower: true, hasWorkingSessions: true))
        #expect(!PCodeKeepAwake.shouldAssert(mode: .whileWorking, onlyOnACPower: false, isOnACPower: true, hasWorkingSessions: false))
        #expect(PCodeKeepAwake.shouldAssert(mode: .whileWorking, onlyOnACPower: false, isOnACPower: false, hasWorkingSessions: true))
        #expect(!PCodeKeepAwake.shouldAssert(mode: .whileWorking, onlyOnACPower: true, isOnACPower: false, hasWorkingSessions: true))
        #expect(PCodeKeepAwake.shouldAssert(mode: .whileWorking, onlyOnACPower: true, isOnACPower: true, hasWorkingSessions: true))
        #expect(PCodeKeepAwake.shouldAssert(mode: .always, onlyOnACPower: false, isOnACPower: false, hasWorkingSessions: false))
        #expect(!PCodeKeepAwake.shouldAssert(mode: .always, onlyOnACPower: true, isOnACPower: false, hasWorkingSessions: true))
        #expect(PCodeKeepAwake.shouldAssert(mode: .always, onlyOnACPower: true, isOnACPower: true, hasWorkingSessions: false))
    }

    @Test func hostsHaveWorkingSessionIgnoresIdleAndWaitingForUser() {
        #expect(!PCodeKeepAwake.hostsHaveWorkingSession([:]))
        #expect(!PCodeKeepAwake.hostsHaveWorkingSession(["s1": makeHost(state: "idle")]))
        #expect(!PCodeKeepAwake.hostsHaveWorkingSession(["s1": makeHost(state: "starting")]))
        #expect(!PCodeKeepAwake.hostsHaveWorkingSession(["s1": makeHost(state: "working", waitingForUser: true)]))
        #expect(PCodeKeepAwake.hostsHaveWorkingSession([
            "s1": makeHost(id: "h1", sessionID: "s1", state: "working", waitingForUser: true),
            "s2": makeHost(id: "h2", sessionID: "s2", state: "working", waitingForUser: false),
        ]))
    }

    @Test func defaultsPersistenceAndRestoreOnApply() {
        let scratch = PCodeScratchDefaults("keep-awake-persist")
        defer { scratch.remove() }

        let backend1 = MockBackend()
        let monitor1 = MockPowerMonitor()
        let first = PCodeKeepAwake(
            defaults: scratch.defaults,
            backend: backend1,
            powerMonitor: monitor1,
            isOnACPowerReader: { true }
        )
        #expect(first.mode == .off)
        #expect(!first.onlyOnACPower)
        #expect(!first.isAsserting)

        first.mode = .always
        first.onlyOnACPower = true
        #expect(first.isAsserting)
        #expect(monitor1.isRunning)

        // Fresh instance loads persisted preferences and asserts once `apply()` runs.
        let backend2 = MockBackend()
        let monitor2 = MockPowerMonitor()
        let restored = PCodeKeepAwake(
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
        #expect(backend2.acquiredReasons == [PCodeKeepAwake.assertionReason(for: .always)])
        #expect(monitor2.isRunning)
    }

    @Test func whileWorkingTracksHostsAndWorkspaceActivity() {
        let scratch = PCodeScratchDefaults("keep-awake-working")
        defer { scratch.remove() }

        let backend = MockBackend()
        let monitor = MockPowerMonitor()
        let manager = PCodeKeepAwake(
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
        #expect(backend.acquiredReasons == [PCodeKeepAwake.assertionReason(for: .whileWorking)])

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
        let scratch = PCodeScratchDefaults("keep-awake-power")
        defer { scratch.remove() }

        var onAC = true
        let backend = MockBackend()
        let monitor = MockPowerMonitor()
        let manager = PCodeKeepAwake(
            defaults: scratch.defaults,
            backend: backend,
            powerMonitor: monitor,
            isOnACPowerReader: { onAC }
        )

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
        let scratch = PCodeScratchDefaults("keep-awake-switch")
        defer { scratch.remove() }

        let backend = MockBackend()
        let monitor = MockPowerMonitor()
        let manager = PCodeKeepAwake(
            defaults: scratch.defaults,
            backend: backend,
            powerMonitor: monitor,
            isOnACPowerReader: { true }
        )
        manager.setWorkspaceWorking(true)
        manager.mode = .whileWorking
        #expect(backend.acquiredReasons == [PCodeKeepAwake.assertionReason(for: .whileWorking)])

        manager.mode = .always
        #expect(manager.isAsserting)
        #expect(backend.acquiredReasons == [
            PCodeKeepAwake.assertionReason(for: .whileWorking),
            PCodeKeepAwake.assertionReason(for: .always),
        ])
        #expect(backend.releaseCount == 0)

        manager.stop()
        #expect(!manager.isAsserting)
        #expect(backend.releaseCount == 1)
    }

    @Test func backendFailureSurfacesProblemAndRecovers() {
        let scratch = PCodeScratchDefaults("keep-awake-error")
        defer { scratch.remove() }

        let backend = MockBackend()
        backend.nextError = "IOKit denied"
        let monitor = MockPowerMonitor()
        let manager = PCodeKeepAwake(
            defaults: scratch.defaults,
            backend: backend,
            powerMonitor: monitor,
            isOnACPowerReader: { true }
        )

        manager.mode = .always
        #expect(!manager.isAsserting)
        #expect(manager.problem == "IOKit denied")
        #expect(manager.statusCaption == "IOKit denied")

        // Next reconcile after error clears succeeds.
        backend.nextError = nil
        manager.apply()
        #expect(manager.isAsserting)
        #expect(manager.problem == nil)
    }

    @Test func realIOKitBackendAcquiresAndReleasesCleanly() {
        let backend = PCodeIOKitSleepAssertionBackend()
        #expect(backend.acquire(reason: "PcodeKeepAwakeTests smoke check") == nil)
        #expect(backend.acquire(reason: "PcodeKeepAwakeTests updated reason") == nil)
        backend.release()
        _ = PCodeKeepAwake.currentIsOnACPower()
    }
}
