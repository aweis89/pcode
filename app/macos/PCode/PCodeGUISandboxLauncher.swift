import AppKit

/// Starts what `gui_launch` names: an `.app` bundle, a bundle id, an executable, or
/// iOS Simulator. Apps always start as a new instance, without activating, so an
/// already-running copy the user is working in is never adopted (Simulator excepted:
/// it is a singleton, and only reachable behind its own Settings toggle).
enum PCodeGUILauncher {
    enum Kind: Equatable {
        case bundle(URL)
        case executable(URL)
        case simulator(URL)
    }

    struct Target: Equatable {
        let kind: Kind
        let name: String
        var isSimulator: Bool { if case .simulator = kind { return true } else { return false } }
    }

    struct Launched {
        let pid: pid_t
        let name: String
        let process: Process?
    }

    /// What `target` names, or why it can't be launched. Pure apart from the file system
    /// and Launch Services lookups (`locate`), so tests can stub those.
    static func resolve(
        _ target: String, directory: String, allowSimulator: Bool,
        locate: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        bundleID: (URL) -> String? = { Bundle(url: $0)?.bundleIdentifier }
    ) -> Result<Target, PCodeGUIRefusal> {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["simulator", "ios simulator", PCodeGUIRefusals.simulatorBundleID].contains(trimmed.lowercased()) {
            guard allowSimulator else {
                return .failure(.init(.notAllowed, "iOS Simulator is off; the user can allow it in Settings > Agents > GUI Sandbox."))
            }
            guard let url = locate(PCodeGUIRefusals.simulatorBundleID) else {
                return .failure(.init(.launchFailed, "iOS Simulator isn't installed (it comes with Xcode)."))
            }
            return .success(Target(kind: .simulator(url), name: "Simulator"))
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
            if id?.lowercased() == PCodeGUIRefusals.simulatorBundleID {
                return resolve("simulator", directory: directory, allowSimulator: allowSimulator, locate: locate, bundleID: bundleID)
            }
            if PCodeGUIRefusals.isRefused(bundleID: id) {
                return .failure(.init(.notAllowed, "\(url.lastPathComponent) can't run in the GUI Sandbox."))
            }
            return .success(Target(kind: .bundle(url), name: url.deletingPathExtension().lastPathComponent))
        }
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            return .failure(.init(.badArgs, "\(url.path) isn't executable."))
        }
        // A binary inside a refused bundle is that app.
        if let app = enclosingApp(url), PCodeGUIRefusals.isRefused(bundleID: bundleID(app)) {
            return .failure(.init(.notAllowed, "\(app.lastPathComponent) can't run in the GUI Sandbox."))
        }
        return .success(Target(kind: .executable(url), name: url.lastPathComponent))
    }

    static func enclosingApp(_ url: URL) -> URL? {
        var current = url.deletingLastPathComponent()
        while current.path != "/" {
            if current.pathExtension.lowercased() == "app" { return current }
            current = current.deletingLastPathComponent()
        }
        return nil
    }

    @MainActor
    static func launch(_ target: Target, args: [String], directory: String) async throws -> Launched {
        switch target.kind {
        case .bundle(let url), .simulator(let url):
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.addsToRecentItems = false
            config.arguments = args
            config.promptsUserIfNeeded = false
            config.createsNewApplicationInstance = !target.isSimulator
            let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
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
