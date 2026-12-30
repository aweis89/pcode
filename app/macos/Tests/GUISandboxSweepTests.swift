import AppKit
import Testing
@testable import Pcode

private final class SweepDisplay: VirtualDisplayBackend {
    func create(name: String, size: CGSize) -> Result<(id: CGDirectDisplayID, handle: AnyObject), VirtualDisplayError> {
        .success((901, NSObject()))
    }
    func place(_ id: CGDirectDisplayID, at origin: CGPoint) {}
    func physicalDisplayBounds(excluding id: CGDirectDisplayID?) -> [CGRect] { [CGRect(x: 0, y: 0, width: 1512, height: 982)] }
    func bounds(of id: CGDirectDisplayID) -> CGRect { CGRect(origin: CGPoint(x: 5000, y: 0), size: VirtualDisplay.size) }
    func existingDisplay() -> CGDirectDisplayID? { nil }
    func isOnline(_ id: CGDirectDisplayID) -> Bool { false }
    func requestFromProvider() -> Bool { false }
    func withCreationLock<T>(_ body: () -> T) -> T { body() }
}

/// Stands in for apps that take as long to answer as the test likes.
@MainActor private final class SlowApps {
    var sweeps: [GUISandboxSweep] = []
    private var waiting: [CheckedContinuation<GUISandboxSweep.Report, Never>] = []

    func run(_ sweep: GUISandboxSweep) async -> GUISandboxSweep.Report {
        sweeps.append(sweep)
        return await withCheckedContinuation { waiting.append($0) }
    }

    func answer(_ report: GUISandboxSweep.Report = .init()) {
        waiting.removeFirst().resume(returning: report)
    }
}

struct GUISandboxSweepTests {
    @Test func aStuckAppIsAskedLessAndLessButNeverGivenUpOn() {
        var backoff = GUISandboxBackoff()
        var now = ContinuousClock.now
        for wait in [2, 4, 8, 8, 8] {
            #expect(backoff.isDue(1, at: now))
            backoff.record([1, 2], stuck: [1], at: now)
            #expect(backoff.isDue(2, at: now))
            now += .seconds(wait) - .milliseconds(1)
            #expect(!backoff.isDue(1, at: now))
            // Asked out of turn, by a launch: the wait stays as it was.
            backoff.record([1], stuck: [1], at: now)
            now += .milliseconds(1)
        }
        backoff.record([1], stuck: [], at: now)
        #expect(backoff.isDue(1, at: now))
        // Answering starts it over.
        backoff.record([1], stuck: [1], at: now)
        #expect(backoff.isDue(1, at: now + .seconds(2)))
        backoff.keep(only: [])
        #expect(backoff.isDue(1, at: now))
    }

    /// A sandbox whose one session has a process running.
    @MainActor private func running(_ apps: SlowApps) throws -> (GUISandbox, GUISandboxSession, pid_t) {
        let defaults = try #require(UserDefaults(suiteName: "sweep-\(UUID().uuidString)"))
        let sandbox = GUISandbox(display: VirtualDisplay(backend: SweepDisplay()), defaults: defaults)
        sandbox.isLocked = { false }
        sandbox.runSweep = { await apps.run($0) }
        let session = sandbox.session("s", directory: "/tmp")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        _ = sandbox.display.acquire(session.holderKey)
        session.processes[process.processIdentifier] = process
        session.admit(process.processIdentifier, name: "sleep")
        return (sandbox, session, process.processIdentifier)
    }

    @MainActor private func wait(until done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done())
    }

    @Test @MainActor func aSlowAppIsNotAskedAgainUntilItAnswersThenBacksOff() async throws {
        let apps = SlowApps()
        let (sandbox, session, pid) = try running(apps)
        defer { sandbox.endSession(session.id) }
        sandbox.sweepOnce()
        try await wait { apps.sweeps.count == 1 }
        #expect(apps.sweeps[0].pids == [pid] && apps.sweeps[0].unasked == [pid])
        // Still waiting: ticks go by without piling up more questions.
        sandbox.sweepOnce()
        #expect(session.isSweeping)
        apps.answer(.init(stuck: [pid]))
        try await wait { !session.isSweeping }
        #expect(apps.sweeps.count == 1)

        sandbox.sweepOnce()
        try await wait { apps.sweeps.count == 2 }
        #expect(apps.sweeps[1].pids.isEmpty && apps.sweeps[1].display != nil)
        apps.answer()
        try await wait { !session.isSweeping }

        // The user has the apps: still looked at, but not moved.
        session.takenOver = true
        sandbox.sweepOnce()
        try await wait { apps.sweeps.count == 3 }
        #expect(apps.sweeps[2].display == nil)
        apps.answer()
        try await wait { !session.isSweeping }
    }

    @Test @MainActor func windowsMovedAfterTheUserTookThemBackAreStrays() throws {
        let (sandbox, session, pid) = try running(SlowApps())
        defer { sandbox.endSession(session.id) }
        let bounds = try #require(sandbox.display.bounds), window = AXElement.application(pid)
        #expect(sandbox.strays(among: [window], display: bounds).isEmpty)
        #expect(sandbox.strays(among: [window], display: .zero).count == 1)
        session.takenOver = true
        #expect(sandbox.strays(among: [window], display: bounds).count == 1)
        session.takenOver = false
        // Device Hub's other windows aren't this session's.
        session.deviceHub = DeviceHubWindow(pid: pid, id: 1 << 30, title: "", opened: false)
        #expect(sandbox.strays(among: [window], display: bounds).count == 1)
        session.deviceHub = nil
        sandbox.endSession(session.id)
        #expect(sandbox.strays(among: [window], display: bounds).count == 1)
    }
}
