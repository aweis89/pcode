import AppKit

/// Starts what `gui_launch` names: an `.app` bundle, a bundle id, an executable, or
/// iOS Simulator. Apps start as a new instance, without activating, so a copy the user is
/// working in is left alone. Many allow only one: `runningCopies` then finds the open one
/// (`GUISandbox.useOpenCopy`). Simulator is always shared, behind its own Settings toggle.
enum GUILauncher {
    enum Kind: Equatable {
        case bundle(URL)
        case executable(URL)
        case simulator(URL)
        /// Shows simulators since Xcode 27, and real devices too: `DeviceHub` opens it.
        case deviceHub(URL)
    }

    struct Target: Equatable {
        let kind: Kind
        let name: String
        var isSimulator: Bool {
            switch kind {
            case .simulator, .deviceHub: true
            case .bundle, .executable: false
            }
        }
        var url: URL {
            switch kind {
            case .bundle(let url), .executable(let url), .simulator(let url), .deviceHub(let url): url
            }
        }
        /// The app bundle it is, or is in.
        var appURL: URL? {
            if case .executable(let url) = kind { return GUILauncher.enclosingApp(url) }
            return url
        }
        var bundleID: String? { appURL.flatMap { Bundle(url: $0)?.bundleIdentifier } }

        /// The app says so itself, so there is no use in trying.
        var allowsOneCopyOnly: Bool {
            appURL.flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "LSMultipleInstancesProhibited") as? Bool } ?? false
        }

        /// This build of the app: a rebuilt one may behave differently.
        var buildKey: String {
            let binary = appURL.flatMap { Bundle(url: $0)?.executableURL } ?? url
            let path = GUILauncher.realPath(binary)
            let built = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
            return "\(path)@\(built?.timeIntervalSince1970 ?? 0)"
        }
    }

    /// A copy of an app that was open before the launch.
    struct RunningCopy: Equatable {
        let pid: pid_t
        let name: String
        let path: String
    }

    /// The copies of `target` that are open, oldest first, wherever they were started from.
    @MainActor
    static func runningCopies(of target: Target) -> [RunningCopy] {
        guard !target.isSimulator, let app = target.appURL, let bundle = Bundle(url: app), let id = bundle.bundleIdentifier else { return [] }
        // Another program inside the bundle isn't the app.
        if case .executable(let url) = target.kind, bundle.executableURL.map(realPath) != realPath(url) { return [] }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { !$0.isTerminated && $0.processIdentifier > 0 }
            .sorted { ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast) }
            .compactMap { copy in
                copy.bundleURL.map {
                    RunningCopy(pid: copy.processIdentifier, name: copy.localizedName ?? target.name, path: realPath($0))
                }
            }
    }

    static func realPath(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    struct Launched {
        let pid: pid_t
        let name: String
        let process: Process?

        /// Whether it ended the way an app does that leaves the work to an open copy, as far as
        /// can be told: only a plain executable says how it ended.
        @MainActor var mayHaveHandedOver: Bool {
            guard let process else { return true }
            return !process.isRunning && process.terminationReason == .exit && process.terminationStatus == 0
        }
    }

    /// What `target` names, or why it can't be launched. Pure apart from the file system
    /// and Launch Services lookups (`locate`), so tests can stub those.
    static func resolve(
        _ target: String, directory: String, allowSimulator: Bool,
        locate: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        bundleID: (URL) -> String? = { Bundle(url: $0)?.bundleIdentifier }
    ) -> Result<Target, GUIRefusal> {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["simulator", "ios simulator", "device hub"].contains(trimmed.lowercased()) || GUIRefusals.showsSimulators(trimmed) {
            guard allowSimulator else {
                return .failure(.init(.notAllowed, "iOS Simulator is off; the user can allow it in Settings > Agents > GUI Sandbox."))
            }
            // Simulator first: it takes every kind of click.
            if let url = locate(GUIRefusals.simulatorBundleID) { return .success(Target(kind: .simulator(url), name: "Simulator")) }
            if let url = locate(GUIRefusals.deviceHubBundleID) { return .success(Target(kind: .deviceHub(url), name: "Device Hub")) }
            return .failure(.init(.launchFailed, "macOS found neither Simulator nor Device Hub, which replaced it in Xcode 27. Install Xcode, or open it once if it is installed."))
        }
        let hasSlash = trimmed.contains("/") || trimmed.hasPrefix("~")
        let url: URL
        if !hasSlash, trimmed.contains("."), let found = locate(trimmed) {
            url = found  // An installed bundle id (some end in ".app" too).
        } else if hasSlash || trimmed.lowercased().hasSuffix(".app") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            url = URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: directory, isDirectory: true)).standardizedFileURL
        } else {
            return .failure(.init(.badArgs, "\"\(trimmed)\" isn't an app path, executable path or installed bundle id."))
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return .failure(.init(.launchFailed, "\(url.path) doesn't exist."))
        }
        if isDirectory.boolValue {
            guard url.pathExtension.lowercased() == "app" else {
                return .failure(.init(.badArgs, "\(url.path) is a folder, not an app bundle."))
            }
            let id = bundleID(url)
            if GUIRefusals.showsSimulators(id) {
                return resolve("simulator", directory: directory, allowSimulator: allowSimulator, locate: locate, bundleID: bundleID)
            }
            if GUIRefusals.isRefused(bundleID: id) {
                return .failure(.init(.notAllowed, "\(url.lastPathComponent) can't run in the GUI Sandbox."))
            }
            return .success(Target(kind: .bundle(url), name: url.deletingPathExtension().lastPathComponent))
        }
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            return .failure(.init(.badArgs, "\(url.path) isn't executable."))
        }
        // A binary inside a bundle is that app.
        if let app = enclosingApp(url), GUIRefusals.showsSimulators(bundleID(app)) {
            return resolve("simulator", directory: directory, allowSimulator: allowSimulator, locate: locate, bundleID: bundleID)
        }
        if let app = enclosingApp(url), GUIRefusals.isRefused(bundleID: bundleID(app)) {
            return .failure(.init(.notAllowed, "\(app.lastPathComponent) can't run in the GUI Sandbox."))
        }
        return .success(Target(kind: .executable(url), name: url.lastPathComponent))
    }

    static func enclosingApp(_ url: URL) -> URL? {
        // A link to a program in an app is still that app.
        var current = url.resolvingSymlinksInPath().deletingLastPathComponent()
        while current.path != "/" {
            if current.pathExtension.lowercased() == "app" { return current }
            current = current.deletingLastPathComponent()
        }
        return nil
    }

    struct NotRunning: LocalizedError {
        var errorDescription: String? {
            "macOS opened it but no process is running. It may be damaged, blocked, or have quit at once."
        }
    }

    /// macOS can report success, with a PID of -1, for a damaged app it never started.
    static func checkStarted(pid: pid_t, exited: Bool) throws {
        if pid <= 0 || exited { throw NotRunning() }
    }

    @MainActor
    static func launch(_ target: Target, args: [String], directory: String) async throws -> Launched {
        switch target.kind {
        case .bundle(let url), .simulator(let url), .deviceHub(let url):
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.addsToRecentItems = false
            config.arguments = args
            config.promptsUserIfNeeded = false
            config.createsNewApplicationInstance = !target.isSimulator
            let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
            try checkStarted(pid: app.processIdentifier, exited: app.isTerminated)
            return Launched(pid: app.processIdentifier, name: app.localizedName ?? target.name, process: nil)
        case .executable(let url):
            let process = Process()
            process.executableURL = url
            process.arguments = args
            process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            return Launched(pid: process.processIdentifier, name: target.name, process: process)
        }
    }
}
