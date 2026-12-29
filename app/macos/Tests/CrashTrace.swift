import Darwin

/// Prints the crashing thread's stack to the test log. Ghostty's crash reporter takes these
/// signals, so macOS writes no report, and the log of a crash on one of GitHub's Macs would
/// otherwise name only the test that was running.
enum CrashTrace {
    private static let signals = [SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS]
    /// Whoever had each signal before, by its number. Allocated here, as a handler must not.
    private nonisolated(unsafe) static let previous = UnsafeMutablePointer<sigaction>.allocate(capacity: Int(NSIG))
    private nonisolated(unsafe) static let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 128)

    static func install() {
        _ = frames
        // The first call loads what the later ones need.
        backtrace(frames, 1)
        for signal in signals {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = { signal in
                backtrace_symbols_fd(CrashTrace.frames, backtrace(CrashTrace.frames, 128), STDERR_FILENO)
                // Returning runs the instruction again, now for the previous handler.
                sigaction(signal, CrashTrace.previous + Int(signal), nil)
                if signal == SIGABRT { raise(signal) }
            }
            sigaction(signal, &action, previous + Int(signal))
        }
    }
}
