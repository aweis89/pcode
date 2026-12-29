import Darwin

/// Prints the crashing thread's stack to the test log. Ghostty's crash reporter gets to crashes
/// before macOS can write a report, so the log of one on GitHub's Macs would otherwise name
/// only the test that was running. A stack overflow still prints nothing.
enum CrashTrace {
    private static let signals = [SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE]
    /// Whoever had each signal before, by its number. Allocated here, as a handler must not.
    private nonisolated(unsafe) static let previous = UnsafeMutablePointer<sigaction>.allocate(capacity: Int(NSIG))
    private nonisolated(unsafe) static let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 128)
    private nonisolated(unsafe) static var isInstalled = false

    static func install() {
        // Twice, and the handler would hand each crash to itself, forever.
        guard !isInstalled else { return }
        isInstalled = true
        // The first call loads what the later ones need.
        backtrace(frames, 1)
        // The reporter takes all but `abort()` as Mach exceptions, which never become signals
        // while it does. So would a debugger: leave that its own.
        if !isBeingDebugged {
            let mask = EXC_MASK_BAD_ACCESS | EXC_MASK_BAD_INSTRUCTION | EXC_MASK_ARITHMETIC | EXC_MASK_BREAKPOINT
            task_set_exception_ports(
                mach_task_self_, exception_mask_t(mask), mach_port_t(MACH_PORT_NULL), EXCEPTION_DEFAULT, THREAD_STATE_NONE)
        }
        for signal in signals {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = { signal in
                backtrace_symbols_fd(CrashTrace.frames, backtrace(CrashTrace.frames, 128), STDERR_FILENO)
                sigaction(signal, CrashTrace.previous + Int(signal), nil)
                // Any other fault repeats on returning, now for the previous handler.
                if signal == SIGABRT { raise(signal) }
            }
            sigaction(signal, &action, previous + Int(signal))
        }
    }

    private static var isBeingDebugged: Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        return sysctl(&name, 4, &info, &size, nil, 0) == 0 && info.kp_proc.p_flag & P_TRACED != 0
    }
}
