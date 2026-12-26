import Foundation

/// Decides when a frozen main thread is worth a stack sample. Pure and clock-free so it
/// can be tested without timers, threads or processes: `HangWatchdog` feeds it the
/// watchdog's ticks and the main thread's heartbeat acks, both as monotonic seconds.
struct HangDetector {
    enum Action: Equatable {
        case none
        /// Send a heartbeat to the main thread and report its ack with `acked(at:)`.
        case heartbeat
        /// Take stack sample number `Int` (1-based) of this hang.
        case sample(Int)
        /// The main thread answered after a hang that was sampled `samples` times.
        case recovered(duration: TimeInterval, samples: Int)
    }

    /// How often the watchdog ticks.
    static let tickInterval: TimeInterval = 1
    /// Capture the trigger before the run loop reaches cleanup, then check where it stalled.
    static let sampleAfter: [TimeInterval] = [1, 5, 30]
    /// A tick this much later than due means the watchdog itself was not running (a
    /// suspended process, a starved machine, a clock that jumped over a sleep), so the
    /// silence says nothing about the main thread.
    static let lateTolerance: TimeInterval = 3

    private var lastTick: TimeInterval?
    /// When the unanswered heartbeat was sent: the start of the hang, if it becomes one.
    private var heartbeatSent: TimeInterval?
    /// Where the sample thresholds count from: `heartbeatSent`, or the last late tick.
    private var measuredFrom: TimeInterval = 0
    private var samples = 0

    mutating func tick(at now: TimeInterval) -> Action {
        let late = lastTick.map { now - $0 > Self.tickInterval + Self.lateTolerance } ?? false
        lastTick = now
        guard heartbeatSent != nil else {
            heartbeatSent = now
            measuredFrom = now
            return .heartbeat
        }
        if late {
            // Restart the measurement. A hang already sampled keeps its start and its count,
            // so it is reported whole without repeating earlier samples.
            measuredFrom = now
            if samples == 0 { heartbeatSent = now }
            return .none
        }
        // Half a tick of slack: timer leeway must not push a sample out to the next tick.
        guard samples < Self.sampleAfter.count,
              now - measuredFrom >= Self.sampleAfter[samples] - Self.tickInterval / 2 else { return .none }
        samples += 1
        return .sample(samples)
    }

    mutating func acked(at now: TimeInterval) -> Action {
        guard let sent = heartbeatSent else { return .none }
        defer { samples = 0 }
        heartbeatSent = nil
        return samples > 0 ? .recovered(duration: now - sent, samples: samples) : .none
    }
}

/// Only fixed labels, never session IDs, paths, titles or input. Times are relative to
/// the first sample, not recovery, so a long stall doesn't age out the triggering action.
struct HangActivity {
    enum Event: String, Sendable {
        case rowEnter, rowExit, folderEnter, folderExit, sidebarClick
        case selectBegin, reselectBegin, selectEnd, parkTranscript, resumeTranscript, reloadTranscript
    }

    private var recent: [(Event, TimeInterval)] = []

    mutating func record(_ event: Event, at time: TimeInterval) {
        if recent.count == 32 { recent.removeFirst() }
        recent.append((event, time))
    }

    func summary(at time: TimeInterval) -> String {
        recent.compactMap { event, stamp in
            guard time - stamp <= 10 else { return nil }
            return "\(event.rawValue)@\(Int(((stamp - time) * 1000).rounded()))ms"
        }.joined(separator: " ")
    }
}

/// Records evidence of a frozen UI (`StallMonitor` covers stalls too short for this). macOS keeps no stack trace of an app that beachballs
/// and is then force-quit, so when the main thread stops answering for a second this
/// runs `/usr/bin/sample` on the app and saves the result under
/// ~/Library/Logs/<bundle id>/hangs/, with onset and recovery in `hangs.log`.
///
/// Idle cost is one main-queue hop a second. All state lives on `queue`.
final class HangWatchdog: @unchecked Sendable {
    static let shared = HangWatchdog()

    /// Sample files kept; older ones are deleted when a new one is written.
    static let keptSamples = 20

    private let queue = DispatchQueue(label: "pcode.hang-watchdog", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var detector = HangDetector()
    private var sampleNames: [String] = []
    private var activity = HangActivity()

    func record(_ event: HangActivity.Event) {
        let time = Self.now
        queue.async { [self] in activity.record(event, at: time) }
    }

    /// Adds a `StallMonitor` report to `stalls.log`, with the UI activity leading up to it.
    func logStall(startedAt start: Date, _ text: @escaping @Sendable () -> String) {
        let time = Self.now
        queue.async { [self] in
            // The activity goes on the first line, so one grep lists every stall and its trigger.
            var lines = text().components(separatedBy: "\n")
            lines[0] += " activity: \(activity.summary(at: time))"
            let stamp = Self.timestamp.string(from: start)
            Self.appendLog("\(stamp) \(lines.joined(separator: "\n"))", to: "stalls.log", rotatingAt: 2_000_000)
        }
    }

    /// Starts watching; later calls do nothing. Off under tests, which stall the main
    /// thread on purpose.
    func start() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        StallMonitor.shared.start()
        StallMonitor.shared.watchInput()
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let interval = HangDetector.tickInterval
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
            timer.setEventHandler { [self] in perform(detector.tick(at: Self.now)) }
            timer.resume()
            self.timer = timer
        }
    }

    /// Monotonic seconds. Does not advance while the Mac sleeps, so sleep is not a hang.
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func perform(_ action: HangDetector.Action) {
        switch action {
        case .none:
            break
        case .heartbeat:
            DispatchQueue.main.async { [self] in
                queue.async { [self] in perform(detector.acked(at: Self.now)) }
            }
        case .sample(let index):
            let now = Self.now
            let name = Self.takeSample(seconds: index == 1 ? 1 : 3)
            if let name { sampleNames.append(name) }
            // Preserve context even if the user has to force-quit before recovery.
            if index == 1 {
                let stamp = Self.timestamp.string(from: Date())
                Self.appendLog("\(stamp) first sample: \(name ?? "failed") activity: \(activity.summary(at: now))")
            }
        case .recovered(let duration, _):
            let start = Self.timestamp.string(from: Date(timeIntervalSinceNow: -duration))
            let seconds = String(format: "%.1f", duration)
            Self.appendLog("\(start) hang \(seconds)s samples: \(sampleNames.joined(separator: ", "))")
            sampleNames = []
        }
    }

    /// `20261217T101502Z`: sorts by time and is safe in a file name.
    private static let timestamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withYear, .withMonth, .withDay, .withTime, .withTimeZone]
        return formatter
    }()

    private static var directory: URL? {
        guard let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return nil }
        let hangs = logs.appendingPathComponent("Logs/\(Bundle.main.bundleIdentifier ?? "Pcode")/hangs", isDirectory: true)
        try? FileManager.default.createDirectory(at: hangs, withIntermediateDirectories: true)
        return hangs
    }

    /// The sample files in `names` to delete so that at most `keep` remain, oldest first.
    static func staleSamples(in names: [String], keep: Int) -> [String] {
        let samples = names.filter { $0.hasPrefix("hang-") && $0.hasSuffix(".txt") }.sorted()
        return Array(samples.dropLast(max(keep, 0)))
    }

    /// Launches `sample` without waiting for it (it writes the file
    /// itself) and returns the file's name, or nil if it could not be started.
    private static func takeSample(seconds: Int) -> String? {
        guard let directory else { return nil }
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for stale in staleSamples(in: existing, keep: keptSamples - 1) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(stale))
        }
        let name = "hang-\(timestamp.string(from: Date())).txt"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        process.arguments = [
            String(ProcessInfo.processInfo.processIdentifier), String(seconds),
            "-file", directory.appendingPathComponent(name).path,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        return name
    }

    /// With `rotatingAt`, a file past that many bytes first becomes `<name>.old`, replacing the last one.
    private static func appendLog(_ line: String, to name: String = "hangs.log", rotatingAt limit: Int? = nil) {
        guard let file = directory?.appendingPathComponent(name) else { return }
        if let limit, let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit {
            let old = file.appendingPathExtension("old")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: file, to: old)
        }
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((line + "\n").utf8))
    }
}
