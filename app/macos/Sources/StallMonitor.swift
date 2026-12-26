import AppKit
import os

/// Measures how long the main thread goes without returning to its run loop. Pure and
/// clock-free, so it can be tested without timers or threads.
struct StallMeter {
    struct Stall: Equatable {
        var duration: TimeInterval
        /// How much of `duration` the main thread was running. Far below it, the thread was
        /// waiting (a lock, a file, another process) or the Mac was too busy to run it.
        var cpu: TimeInterval
    }

    /// Long enough for a click to feel ignored.
    static let threshold: TimeInterval = 0.25

    /// When the main thread last began a stretch of work; nil while it waits for something to do.
    private(set) var busySince: TimeInterval?
    private var cpuAtStart: TimeInterval = 0

    /// The run loop reached one of its steps: whatever ran since the last one is over.
    mutating func mark(busy: Bool, now: TimeInterval, cpu: TimeInterval) -> Stall? {
        defer {
            busySince = busy ? now : nil
            cpuAtStart = cpu
        }
        guard let busySince, now - busySince >= Self.threshold else { return nil }
        return Stall(duration: now - busySince, cpu: cpu - cpuAtStart)
    }
}

/// Records every main-thread stall long enough to notice, with what the thread was doing.
/// `HangWatchdog` only sees freezes of a second or more, which leaves out most of what makes
/// a click feel dropped.
///
/// The run loop reports each step it reaches, so a stall is timed exactly however short, and
/// while one is under way a second thread copies the main thread's stack. That thread wakes at
/// most a few times a second, and not at all while the main thread sleeps. Reports go to `stalls.log`, beside `hangs.log`.
final class StallMonitor: @unchecked Sendable {
    static let shared = StallMonitor { HangWatchdog.shared.logStall(startedAt: $0, $1) }

    /// One stack of the main thread, taken `offset` seconds into a stall.
    struct Snapshot: Equatable {
        var offset: TimeInterval
        var frames: [UInt]
    }

    private struct State {
        var meter = StallMeter()
        var snapshots: [Snapshot] = []
        var watcherParked = false
        var stopped = false
    }

    /// Input that waited this long to be handled is logged even when no single stall explains it.
    private static let slowInput: TimeInterval = 0.2
    /// Past these, `HangWatchdog` takes over with full samples.
    private static let maxSnapshots = 6

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let wake = DispatchSemaphore(value: 0)
    private let report: @Sendable (Date, @escaping @Sendable () -> String) -> Void
    private var observers: [CFRunLoopObserver] = []
    private var inputMonitor: Any?

    /// `report` gets when the wait began, and the text as a closure, so naming the stack's functions stays off the main thread.
    init(report: @escaping @Sendable (Date, @escaping @Sendable () -> String) -> Void) {
        self.report = report
    }

    /// Call once, on the main thread; later calls do nothing.
    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard observers.isEmpty else { return }
        // Work begins before anything else at each step, and rendering ends after everything
        // else as the run loop goes to sleep. A wait in a private run loop mode counts as a stall
        // (idle in `mach_msg`, almost no CPU): the UI isn't served during it either.
        let steps: CFRunLoopActivity = [.entry, .beforeTimers, .beforeSources, .afterWaiting, .exit]
        observe(steps, order: CFIndex.min, busy: true)
        observe(.beforeWaiting, order: CFIndex.max, busy: false)

        let thread = pthread_mach_thread_np(pthread_self())
        let stackTop = UInt(bitPattern: pthread_get_stackaddr_np(pthread_self()))
        let watcher = Thread { [self] in watch(thread: thread, stackTop: stackTop) }
        watcher.name = "pcode.stall-monitor"
        watcher.qualityOfService = .userInitiated
        watcher.start()
    }

    /// Logs clicks and keys that waited too long before the app got to them. Never consumes one.
    func watchInput() {
        guard inputMonitor == nil else { return }
        inputMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .keyDown]
        ) { [report] event in
            let delay = ProcessInfo.processInfo.systemUptime - event.timestamp
            if event.timestamp > 0, delay >= Self.slowInput {
                let name = switch event.type {
                case .leftMouseDown: "mouseDown"
                case .leftMouseUp: "mouseUp"
                default: "keyDown"
                }
                report(Date(timeIntervalSinceNow: -delay)) { "slow input \(name) waited \(Self.milliseconds(delay))" }
            }
            return event
        }
    }

    func stop() {
        observers.forEach { CFRunLoopRemoveObserver(CFRunLoopGetMain(), $0, .commonModes) }
        observers = []
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
        state.withLock { $0.stopped = true }
        wake.signal()
    }

    private func observe(_ steps: CFRunLoopActivity, order: CFIndex, busy: Bool) {
        let observer = CFRunLoopObserverCreateWithHandler(nil, steps.rawValue, true, order) { [weak self] _, _ in
            self?.mark(busy: busy)
        }
        guard let observer else { return }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        observers.append(observer)
    }

    private func mark(busy: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let cpu = TimeInterval(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9
        let (stall, snapshots, unpark) = state.withLock { state in
            let stall = state.meter.mark(busy: busy, now: now, cpu: cpu)
            let snapshots = state.snapshots
            if !snapshots.isEmpty { state.snapshots = [] }
            let unpark = busy && state.watcherParked
            if unpark { state.watcherParked = false }
            return (stall, snapshots, unpark)
        }
        if unpark { wake.signal() }
        if let stall { report(Date(timeIntervalSinceNow: -stall.duration)) { Self.describe(stall, snapshots: snapshots) } }
    }

    // MARK: The watcher thread

    private func watch(thread: thread_act_t, stackTop: UInt) {
        let capacity = 512
        let buffer = UnsafeMutablePointer<UInt>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        while true {
            let (since, taken, stopped) = state.withLock { ($0.meter.busySince, $0.snapshots.count, $0.stopped) }
            if stopped { return }
            if let since {
                let offset = ProcessInfo.processInfo.systemUptime - since
                let due = StallMeter.threshold * Double(taken + 1)
                if taken >= Self.maxSnapshots {
                    Thread.sleep(forTimeInterval: StallMeter.threshold)
                } else if offset < due {
                    // Usually this work is long over by then, and other work is measured instead.
                    Thread.sleep(forTimeInterval: due - offset)
                } else {
                    let count = PcodeCopyThreadStack(thread, stackTop, buffer, capacity)
                    let frames = Array(UnsafeBufferPointer(start: buffer, count: count))
                    state.withLock { state in
                        // The stall may have ended while the stack was read.
                        guard state.meter.busySince == since else { return }
                        state.snapshots.append(Snapshot(offset: offset, frames: frames))
                    }
                }
            } else {
                let parked = state.withLock { state in
                    state.watcherParked = state.meter.busySince == nil && !state.stopped
                    return state.watcherParked
                }
                if parked { wake.wait() }
            }
        }
    }

    // MARK: Reports

    static func describe(_ stall: StallMeter.Stall, snapshots: [Snapshot]) -> String {
        var lines = ["stall \(milliseconds(stall.duration)) cpu \(milliseconds(stall.cpu))"]
        var previous: [UInt]?
        for snapshot in snapshots {
            if snapshot.frames == previous {
                lines.append("  at \(milliseconds(snapshot.offset)): same stack")
                continue
            }
            previous = snapshot.frames
            lines.append("  at \(milliseconds(snapshot.offset)):")
            lines += condensed(snapshot.frames.map(symbol)).map { "    " + $0 }
        }
        return lines.joined(separator: "\n")
    }

    struct Symbol {
        var text: String
        /// In the app itself rather than a system library.
        var isApp: Bool
    }

    /// The innermost frames, then only the app's own: a SwiftUI update is hundreds of frames
    /// deep, and what matters is where it is and which of our code got it there.
    static func condensed(_ frames: [Symbol], innermost: Int = 12, limit: Int = 60) -> [String] {
        var lines: [String] = []
        var skipped = false
        for (index, frame) in frames.enumerated() {
            guard lines.count < limit else { return lines + ["…"] }
            guard index < innermost || frame.isApp else {
                skipped = true
                continue
            }
            if skipped { lines.append("…") }
            skipped = false
            lines.append(frame.text)
        }
        return lines
    }

    private static let bundlePath = Bundle.main.bundlePath

    private static func symbol(at address: UInt) -> Symbol {
        var info = Dl_info()
        guard let pointer = UnsafeRawPointer(bitPattern: address), dladdr(pointer, &info) != 0,
              let path = info.dli_fname.map({ String(cString: $0) })
        else { return Symbol(text: "0x" + String(address, radix: 16), isApp: false) }
        let image = (path as NSString).lastPathComponent
        let isApp = path.hasPrefix(bundlePath)
        guard let name = info.dli_sname, let start = info.dli_saddr else {
            // Enough for `atos -o <image> -offset`.
            let offset = address - UInt(bitPattern: info.dli_fbase)
            return Symbol(text: "\(image) +0x\(String(offset, radix: 16))", isApp: isApp)
        }
        var text = String(cString: name)
        if let demangled = swift_demangle(name, strlen(name), nil, nil, 0) {
            text = String(cString: demangled)
            free(demangled)
        }
        return Symbol(text: "\(image) \(text) +\(address - UInt(bitPattern: start))", isApp: isApp)
    }

    private static func milliseconds(_ seconds: TimeInterval) -> String {
        "\(Int((seconds * 1000).rounded()))ms"
    }
}
