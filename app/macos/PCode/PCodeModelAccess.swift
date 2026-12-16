import AppKit

/// Settings > Model Access: the debug socket on a fixed path, so models
/// in pcode sessions can see Pcode.app (and, with Full control, drive it)
/// without macOS Screen Recording or Accessibility permission. Agents reach it
/// with `pcode app-ui` (`src/pcode/app_ui.py`).
///
/// The path is apart from `GHOSTTY_DEBUG_SOCKET`'s, so `scripts/gdbg.py launch`
/// (which replaces whatever answers on its socket) never targets this app, and
/// an isolated test build started with that variable keeps its own socket.
@MainActor
final class PCodeModelAccess: ObservableObject {
    enum Mode: String, CaseIterable, Identifiable {
        case off, view, full

        var id: String { rawValue }

        var label: String {
            switch self {
            case .off: return "Off"
            case .view: return "View Only"
            case .full: return "Full Control"
            }
        }
    }

    static let shared = PCodeModelAccess()
    static let defaultsKey = "PCodeModelAccess"

    /// pcode's own socket commands (`PCodeAppHooksImpl.debugCommand`) that only look.
    static let viewCommands: Set<String> = ["menus"]

    @Published var mode: Mode {
        didSet {
            guard mode != oldValue else { return }
            UserDefaults.standard.set(mode.rawValue, forKey: Self.defaultsKey)
            apply()
        }
    }

    /// Why the chosen mode isn't in effect, if it isn't.
    @Published private(set) var problem: String?

    private init() {
        mode = UserDefaults.standard.string(forKey: Self.defaultsKey).flatMap(Mode.init) ?? .off
    }

    /// Any other bundle ID (e.g. `Pcode Dev.app`'s `com.pcode.terminal.dev`)
    /// gets its own socket, `app-debug-dev.sock`, so it never replaces the real
    /// app's, which is the one `pcode app-ui` reaches.
    static func socketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> String {
        let state = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        let name = PCodeOpenURLServer.sanitizedBundleSuffix(bundleIdentifier).map { "app-debug-\($0).sock" }
            ?? "app-debug.sock"
        return (state as NSString).appendingPathComponent("pcode/\(name)")
    }

    /// Open, change or close the socket to match `mode`. Idempotent, so it
    /// runs at launch and on every change.
    func apply() {
        let path = Self.socketPath()
        switch mode {
        case .off:
            DebugSocket.stop()
            problem = nil
            return
        case .view, .full:
            // A model must not observe or drive the vault through the app UI socket.
            if #available(macOS 15.4, *) { PCodeBitwardenBrowser.shared.end() }
        }
        if let current = DebugSocket.shared, current.fromEnvironment {
            problem = "This app was started with GHOSTTY_DEBUG_SOCKET, which takes precedence."
            return
        }
        try? FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let access: DebugSocket.Access = mode == .full ? .full : .viewOnly(extra: Self.viewCommands)
        problem = DebugSocket.start(path: path, access: access)
            ? nil
            : "Could not listen on \(path) (another Pcode.app may hold it)."
    }
}
