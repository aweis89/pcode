import Foundation

/// How a settled call ended and how its output reads, for rows and tallies.
extension PeekToolCall {
    /// Ran and exited non-zero in the ordinary way (grep found nothing, tests failed):
    /// settled, but neither a success nor a failure to run.
    var exitedNonZero: Bool { !failed && (exitCode ?? 0) != 0 }

    /// A job someone chose to stop. Its exit code is only the stop signal (the host reports
    /// -15 even when it never read one), so the row says "stopped" and leaves the code out.
    var wasStopped: Bool {
        exitedNonZero && !isRunning && isShellLike && collapsedShellSubject.hasSuffix(" → stopped")
    }

    /// Whether a command counts as failed where commands are tallied: it failed to run or
    /// exited non-zero, and nobody stopped it.
    var failedAsCommand: Bool { failed || (exitedNonZero && !wasStopped) }

    /// Output written for a reader, so shown as Markdown: a sub-agent's report, or what
    /// loading a capability added. Older transcripts hold that call's bare JSON result.
    var outputIsMarkdown: Bool {
        isDelegate || (name.lowercased() == "load_capability" && !output.hasPrefix("{"))
    }
}
