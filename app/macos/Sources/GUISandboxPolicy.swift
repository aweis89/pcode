import AppKit
import Darwin

/// Which processes one coding session may see and drive on the GUI Sandbox.
///
/// Only what the session launched with `gui_launch` (and those processes' children,
/// for launchers like `npm start` or Electron's CLI), apps that were already open and that it
/// was given instead, plus iOS Simulator when the user opted in. Pcode itself, credential
/// stores and apps the user denied are refused even then.
struct GUIAllowlist: Equatable {
    private(set) var launched: Set<pid_t> = []
    /// The user's own running apps. Not their children: what a terminal or an editor has
    /// started is none of the session's business.
    private(set) var borrowed: Set<pid_t> = []
    /// Bundle IDs denied in Settings, as `GUISandboxApp.key`.
    var denied: Set<String> = []
    /// Simulator's PID, admitted only while the Settings toggle is on.
    var simulator: pid_t?

    mutating func admit(_ pid: pid_t) { launched.insert(pid) }

    mutating func borrow(_ pid: pid_t) { borrowed.insert(pid) }

    mutating func remove(_ pid: pid_t) {
        launched.remove(pid)
        borrowed.remove(pid)
        if simulator == pid { simulator = nil }
    }

    /// Processes that count with everything they start.
    private var parents: Set<pid_t> { simulator.map { launched.union([$0]) } ?? launched }
    var roots: Set<pid_t> { parents.union(borrowed) }
    var isEmpty: Bool { roots.isEmpty }

    /// Whether `pid` is (a descendant of) a process this session may drive.
    func allows(_ pid: pid_t, process: GUIProcessInfo = .live) -> Bool {
        guard pid > 0, !GUIRefusals.isRefused(pid: pid, process: process) else { return false }
        // Started some other way (by a script, say), it skipped the Settings toggle.
        let bundleID = process.bundleID(pid)
        guard pid == simulator || !GUIRefusals.showsSimulators(bundleID) else { return false }
        if let bundleID, denied.contains(GUISandboxApp.key(bundleID)) { return false }
        if borrowed.contains(pid) { return true }
        let parents = self.parents
        var current = pid
        // Bounded walk: launchd (1) ends it, and a cycle can't run forever.
        for _ in 0..<32 {
            if parents.contains(current) { return true }
            guard let parent = process.parent(current), parent > 1, parent != current else { return false }
            current = parent
        }
        return false
    }
}

/// What the policy asks of the process table, so tests can supply a fake one.
struct GUIProcessInfo {
    var parent: (pid_t) -> pid_t?
    var bundleID: (pid_t) -> String?
    var ownPID: pid_t

    static let live = GUIProcessInfo(
        parent: { pid in
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
            return info.kp_eproc.e_ppid
        },
        bundleID: { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier },
        ownPID: getpid()
    )
}

/// Apps no session may ever launch, see or drive.
enum GUIRefusals {
    static let simulatorBundleID = "com.apple.iphonesimulator"
    /// Simulator's replacement since Xcode 27; see `DeviceHub`.
    static let deviceHubBundleID = "com.apple.dt.Devices"

    static func showsSimulators(_ bundleID: String?) -> Bool {
        [simulatorBundleID, deviceHubBundleID].contains { $0.caseInsensitiveCompare(bundleID ?? "") == .orderedSame }
    }

    /// Exact bundle ids, and prefixes ending in ".", of credential stores and system UI
    /// that guards secrets or settings.
    static let refusedBundles: [String] = [
        "com.1password.", "com.agilebits.", "com.bitwarden.", "com.lastpass.",
        "com.dashlane.", "com.keepassxc.", "org.keepassxc.", "com.enpass.", "in.sinew.Enpass",
        "com.apple.keychainaccess", "com.apple.Passwords", "com.apple.systempreferences",
        "com.apple.SecurityAgent", "com.apple.loginwindow", "com.apple.systemuiserver",
    ]

    static func isRefused(bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased(), !id.isEmpty else { return false }
        if let own = Bundle.main.bundleIdentifier?.lowercased(), id == own { return true }
        return refusedBundles.contains { entry in
            let entry = entry.lowercased()
            return entry.hasSuffix(".") ? id.hasPrefix(entry) : id == entry
        }
    }

    static func isRefused(pid: pid_t, process: GUIProcessInfo) -> Bool {
        pid == process.ownPID || isRefused(bundleID: process.bundleID(pid))
    }
}
