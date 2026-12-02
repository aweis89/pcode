import AppKit
import Foundation

/// Resolves and launches the user's preferred external editor at an optional file line,
/// falling back to `NSWorkspace.shared.open` when no GUI editor is configured, found, or
/// launchable without a TTY.
enum PCodeExternalEditor {
    /// `UserDefaults` key for overriding `$VISUAL` / `$EDITOR` inside Pcode.app.
    static let userDefaultsKey = "PCodeExternalEditor"

    /// A resolved external editor invocation produced from an editor command string.
    struct LaunchSpec: Equatable, Hashable, Sendable {
        let executable: String
        let arguments: [String]
        /// True when the resolved command is a terminal-only editor (e.g. `nvim`, `vim`, `nano`, `emacs`)
        /// that should not be launched headless without a TTY.
        let isTerminalEditor: Bool
    }

    private static let gotoLineEditors: Set<String> = [
        "code",
        "code-insiders",
        "cursor",
        "windsurf",
        "codium",
        "vscodium",
    ]

    private static let colonLineEditors: Set<String> = [
        "zed",
        "subl",
        "sublime",
        "mate",
    ]

    private static let plusLineEditors: Set<String> = [
        "nvim",
        "vim",
        "vi",
        "nano",
        "emacs",
        "emacsclient",
        "hx",
        "helix",
        "micro",
        "bbedit",
    ]

    private static let dashLineFlagEditors: Set<String> = [
        "idea",
        "pycharm",
        "webstorm",
        "goland",
        "clion",
        "rubymine",
        "phpstorm",
        "rider",
        "fleet",
    ]

    /// GUI editors that open a directory as a project/workspace window, so a folder can go
    /// to them instead of Finder. Anything else (an unknown command, a terminal editor)
    /// keeps Finder for folders, since we can't tell what it would do with one.
    private static let directoryEditors: Set<String> = gotoLineEditors
        .union(colonLineEditors)
        .union(dashLineFlagEditors)
        .union(["bbedit"])

    private static let terminalOnlyEditors: Set<String> = [
        "nvim",
        "vim",
        "vi",
        "nano",
        "emacs",
        "hx",
        "helix",
        "micro",
        "pico",
        "joe",
        "kak",
    ]

    private static let fallbackSearchDirectories: [String] = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "~/.local/bin",
        "/usr/bin",
        "/bin",
        "/Applications/Visual Studio Code.app/Contents/Resources/app/bin",
        "/Applications/Cursor.app/Contents/Resources/app/bin",
        "/Applications/Zed.app/Contents/MacOS",
        "/Applications/Sublime Text.app/Contents/SharedSupport/bin",
    ]

    /// Returns the preferred editor command string by checking `UserDefaults` (`PCodeExternalEditor`),
    /// then `$VISUAL`, then `$EDITOR`.
    static func preferredEditorCommand(
        userDefaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let candidates = [
            userDefaults.string(forKey: userDefaultsKey),
            environment["VISUAL"],
            environment["EDITOR"],
        ]
        for candidate in candidates {
            guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty
            else { continue }
            return trimmed
        }
        return nil
    }

    /// Splits a shell-style editor command string (supporting single quotes, double quotes,
    /// and backslash escapes) into `[executable, flag...]`.
    static func splitCommand(_ command: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaping = false
        var hasToken = false

        for ch in command {
            if escaping {
                current.append(ch)
                escaping = false
                hasToken = true
                continue
            }

            if inSingleQuote {
                if ch == "'" {
                    inSingleQuote = false
                } else {
                    current.append(ch)
                }
                hasToken = true
                continue
            }

            if inDoubleQuote {
                if ch == "\"" {
                    inDoubleQuote = false
                } else if ch == "\\" {
                    escaping = true
                } else {
                    current.append(ch)
                }
                hasToken = true
                continue
            }

            switch ch {
            case "\\":
                escaping = true
                hasToken = true
            case "'":
                inSingleQuote = true
                hasToken = true
            case "\"":
                inDoubleQuote = true
                hasToken = true
            case let c where c.isWhitespace:
                if hasToken {
                    tokens.append(current)
                    current = ""
                    hasToken = false
                }
            default:
                current.append(ch)
                hasToken = true
            }
        }

        if escaping {
            current.append("\\")
        }
        if hasToken {
            tokens.append(current)
        }
        return tokens
    }

    /// Resolves a bare command name or path to an executable file on disk, checking `$PATH`
    /// first and common macOS GUI-app CLI locations as fallback.
    static func resolveExecutable(
        _ command: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> String? {
        guard !command.isEmpty else { return nil }
        if command.contains("/") {
            let expanded = (command as NSString).expandingTildeInPath
            return isExecutableRegularFile(atPath: expanded, fileManager: fileManager) ? expanded : nil
        }

        var searchDirs: [String] = []
        if let pathEnv = environment["PATH"], !pathEnv.isEmpty {
            searchDirs.append(contentsOf: pathEnv.split(separator: ":").map(String.init))
        }
        searchDirs.append(contentsOf: fallbackSearchDirectories)

        var seen = Set<String>()
        for rawDir in searchDirs {
            let dir = (rawDir as NSString).expandingTildeInPath
            guard !dir.isEmpty, seen.insert(dir).inserted else { continue }
            let candidate = (dir as NSString).appendingPathComponent(command)
            if isExecutableRegularFile(atPath: candidate, fileManager: fileManager) {
                return candidate
            }
        }
        return nil
    }

    private static func isExecutableRegularFile(atPath path: String, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        return fileManager.isExecutableFile(atPath: path)
    }

    /// Builds a `LaunchSpec` for opening `path` (optionally at 1-based `line`) with the given
    /// editor command string and executable resolver.
    static func launchSpec(
        path: String,
        line: Int?,
        editorEnv: String?,
        executableResolver: (String) -> String? = { resolveExecutable($0) }
    ) -> LaunchSpec? {
        guard let editorEnv else { return nil }
        let tokens = splitCommand(editorEnv)
        guard let rawCommand = tokens.first, !rawCommand.isEmpty else { return nil }
        guard let executable = executableResolver(rawCommand), !executable.isEmpty else {
            return nil
        }

        let baseArgs = Array(tokens.dropFirst())
        let editorName = (rawCommand as NSString).lastPathComponent.lowercased()
        let isTerminal = isTerminalEditor(name: editorName, baseArgs: baseArgs)
        let targetArgs = formattedTargetArguments(
            editorName: editorName,
            baseArgs: baseArgs,
            path: path,
            line: line
        )
        return LaunchSpec(
            executable: executable,
            arguments: baseArgs + targetArgs,
            isTerminalEditor: isTerminal
        )
    }

    struct FileLinkTarget: Equatable {
        let path: String
        let line: Int?
    }

    private static let lineFragmentRegex = try! NSRegularExpression(
        pattern: #"^(?:L(\d+)(?:(?:C\d+)?(?:-(?:L?\d+(?:C\d+)?))?|:\d+)?|line=(\d+)|(\d+))$"#,
        options: [.caseInsensitive]
    )
    private static let colonLineColRegex = try! NSRegularExpression(pattern: #"^(.*):(\d+):\d+$"#)
    private static let colonLineRegex = try! NSRegularExpression(pattern: #"^(.*):(\d+)$"#)

    private static let nonTextExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "bmp", "ico", "icns", "tiff", "tif", "heic", "heif", "avif",
        "mp3", "wav", "m4a", "aac", "flac", "ogg", "opus",
        "mp4", "mov", "m4v", "avi", "mkv", "webm",
        "ttf", "otf", "woff", "woff2",
        "pdf", "zip", "gz", "tgz", "tar", "bz2", "xz", "7z", "rar",
        "dmg", "pkg", "iso", "bin", "exe", "dll", "dylib", "so", "o", "a", "wasm",
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key",
    ]

    /// Decodes a local `file://` URL into its filesystem path and optional 1-based line number.
    /// Returns `nil` for non-`file` URLs, relative `file:` URLs, non-local hosts, credentials/ports,
    /// NUL bytes, or empty paths.
    static func fileTarget(
        for url: URL,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> FileLinkTarget? {
        guard url.scheme?.lowercased() == "file" else { return nil }
        guard url.absoluteString.lowercased().hasPrefix("file://") else { return nil }
        guard url.user == nil, url.password == nil, url.port == nil else { return nil }
        if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" {
            return nil
        }
        guard !url.path(percentEncoded: true).lowercased().contains("%00") else { return nil }
        var path = url.path
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }

        var line: Int? = url.fragment.flatMap(parseLineFragment)
        if line == nil, !fileExists(path) {
            for regex in [colonLineColRegex, colonLineRegex] {
                let nsPath = path as NSString
                let fullRange = NSRange(location: 0, length: nsPath.length)
                if let match = regex.firstMatch(in: path, range: fullRange),
                   match.numberOfRanges >= 3
                {
                    let candidate = nsPath.substring(with: match.range(at: 1))
                    if candidate.hasPrefix("/"), fileExists(candidate) {
                        path = candidate
                        if let parsed = Int(nsPath.substring(with: match.range(at: 2))), parsed >= 1 {
                            line = parsed
                        }
                        break
                    }
                }
            }
        }
        return FileLinkTarget(path: path, line: line)
    }

    struct InspectorFileLinkTarget: Equatable {
        let path: String
        let startLine: Int?
        let endLine: Int?
    }

    private static let lineRangeFragmentRegex = try! NSRegularExpression(
        pattern: #"^L(\d+)(?:C\d+)?-L?(\d+)(?:C\d+)?$"#,
        options: [.caseInsensitive]
    )

    /// Decodes a local `file://` URL for opening in the Inspector Files editor, preserving
    /// both start and end line numbers from `#L10-L25` fragments when present.
    static func inspectorFileTarget(
        for url: URL,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> InspectorFileLinkTarget? {
        guard let target = fileTarget(for: url, fileExists: fileExists) else { return nil }
        var endLine: Int? = target.line
        if let fragment = url.fragment {
            let nsFrag = fragment as NSString
            let fullRange = NSRange(location: 0, length: nsFrag.length)
            if let match = lineRangeFragmentRegex.firstMatch(in: fragment, range: fullRange),
               match.numberOfRanges >= 3,
               let start = Int(nsFrag.substring(with: match.range(at: 1))),
               let end = Int(nsFrag.substring(with: match.range(at: 2))),
               start >= 1, end >= start
            {
                endLine = end
            }
        }
        return InspectorFileLinkTarget(path: target.path, startLine: target.line, endLine: endLine)
    }

    /// Returns `true` if `path` exists as a regular text file within the inline editor's size limit.
    static func canOpenInInspectorFiles(atPath path: String) -> Bool {
        let resolvedURL = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let values = try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true
        else { return false }
        if let fileSize = values.fileSize, Int64(fileSize) > PCodeInspectorFilesStore.maxEditableFileBytes {
            return false
        }
        return isLikelyTextFile(atPath: resolvedURL.path)
    }

    private static func parseLineFragment(_ fragment: String) -> Int? {
        let nsFrag = fragment as NSString
        let fullRange = NSRange(location: 0, length: nsFrag.length)
        guard let match = lineFragmentRegex.firstMatch(in: fragment, range: fullRange) else {
            return nil
        }
        for group in 1..<match.numberOfRanges {
            let range = match.range(at: group)
            if range.location != NSNotFound,
               let parsed = Int(nsFrag.substring(with: range)),
               parsed >= 1
            {
                return parsed
            }
        }
        return nil
    }

    /// Best-effort check for whether a regular file at `path` is text suitable for a code editor
    /// rather than an image, PDF, archive, or binary file that belongs in the OS default handler.
    static func isLikelyTextFile(atPath path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        if !ext.isEmpty, nonTextExtensions.contains(ext) {
            return false
        }
        guard let handle = FileHandle(forReadingAtPath: path) else {
            return false
        }
        defer { try? handle.close() }
        let chunk = handle.readData(ofLength: 8192)
        if chunk.isEmpty {
            return true
        }
        return !chunk.contains(0)
    }

    /// Opens a local `file://` URL (supporting `#L<n>`, `#L<n>-L<m>`, and `:line` suffixes).
    /// Plain directories open via `openDirectory(path:)`, macOS file packages (`.app`, `.pkg`, etc.) are revealed
    /// rather than executed, non-text files open with `NSWorkspace`, and text files open in the
    /// preferred GUI editor. Returns `false` if the URL is invalid, missing, or fails to open.
    @discardableResult
    static func open(fileURL url: URL) -> Bool {
        open(
            fileURL: url,
            fileStatus: { path in
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
                    return .missing
                }
                if NSWorkspace.shared.isFilePackage(atPath: path) {
                    return .package
                }
                return isDir.boolValue ? .directory : .regularFile
            },
            isTextFile: { isLikelyTextFile(atPath: $0) },
            editorOpener: { path, line in open(path: path, line: line) },
            directoryOpener: { openDirectory(path: $0) },
            workspaceOpener: { NSWorkspace.shared.open($0) },
            packageRevealer: { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        )
    }

    enum FileURLStatus: Equatable {
        case missing
        case directory
        case package
        case regularFile
    }

    /// Testable core implementation of `open(fileURL:)`.
    @discardableResult
    static func open(
        fileURL url: URL,
        fileStatus: (String) -> FileURLStatus,
        isTextFile: (String) -> Bool,
        editorOpener: (String, Int?) -> Bool,
        directoryOpener: (String) -> Bool,
        workspaceOpener: (URL) -> Bool,
        packageRevealer: (URL) -> Void
    ) -> Bool {
        guard let target = fileTarget(for: url, fileExists: { fileStatus($0) != .missing }) else {
            return false
        }
        switch fileStatus(target.path) {
        case .missing:
            return false
        case .package:
            packageRevealer(URL(fileURLWithPath: target.path))
            return true
        case .directory:
            return directoryOpener(target.path)
        case .regularFile:
            if isTextFile(target.path) {
                return editorOpener(target.path, target.line)
            }
            return workspaceOpener(URL(fileURLWithPath: target.path))
        }
    }

    /// Opens `path` (at `line` when supported) in the user's preferred GUI editor,
    /// falling back to `NSWorkspace.shared.open` if no GUI editor is resolved or launch fails.
    @discardableResult
    static func open(path: String, line: Int? = nil) -> Bool {
        let editorEnv = preferredEditorCommand()
        return open(
            path: path,
            line: line,
            editorEnv: editorEnv,
            executableResolver: { resolveExecutable($0) },
            processLauncher: launchDetached,
            workspaceOpener: { url in
                NSWorkspace.shared.open(url)
            }
        )
    }

    /// Opens the folder `path` in the preferred editor when it opens folders as projects
    /// (VS Code, Cursor, Zed, Sublime, JetBrains...), otherwise in Finder.
    @discardableResult
    static func openDirectory(path: String) -> Bool {
        var isDir: ObjCBool = false
        let expanded = (path as NSString).expandingTildeInPath
        // An editor would "open" a missing folder as an empty window and report success.
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        return openDirectory(
            path: path,
            editorEnv: preferredEditorCommand(),
            executableResolver: { resolveExecutable($0) },
            processLauncher: launchDetached,
            workspaceOpener: { NSWorkspace.shared.open($0) }
        )
    }

    /// The launch for opening a folder, or nil when the editor isn't one known to take one.
    static func directoryLaunchSpec(
        path: String,
        editorEnv: String?,
        executableResolver: (String) -> String? = { resolveExecutable($0) }
    ) -> LaunchSpec? {
        guard let editorEnv,
              let rawCommand = splitCommand(editorEnv).first,
              directoryEditors.contains((rawCommand as NSString).lastPathComponent.lowercased())
        else { return nil }
        return launchSpec(path: path, line: nil, editorEnv: editorEnv, executableResolver: executableResolver)
    }

    /// Testable core implementation of `openDirectory(path:)`.
    @discardableResult
    static func openDirectory(
        path: String,
        editorEnv: String?,
        executableResolver: (String) -> String?,
        processLauncher: (LaunchSpec) throws -> Void,
        workspaceOpener: (URL) -> Bool
    ) -> Bool {
        let expandedPath = (path as NSString).expandingTildeInPath
        if let spec = directoryLaunchSpec(
            path: expandedPath,
            editorEnv: editorEnv,
            executableResolver: executableResolver
        ) {
            do {
                try processLauncher(spec)
                return true
            } catch {
                // Fall back to Finder if launching the editor binary fails.
            }
        }
        return workspaceOpener(URL(fileURLWithPath: expandedPath, isDirectory: true))
    }

    private static func launchDetached(_ spec: LaunchSpec) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: spec.executable)
        process.arguments = spec.arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    /// Whether `path` should stay in the built-in editor rather than go to `open(path:)`:
    /// Markdown when no GUI editor is configured, since the system handler would hand
    /// it to whatever owns `.md` (often a notes app) instead of an editor.
    static func prefersBuiltInEditor(atPath path: String) -> Bool {
        guard PCodeOpenFileBuffer.isMarkdownPath(path) else { return false }
        let spec = launchSpec(path: path, line: nil, editorEnv: preferredEditorCommand())
        return spec == nil || spec?.isTerminalEditor == true
    }

    /// Testable core implementation of `open(path:line:)`.
    @discardableResult
    static func open(
        path: String,
        line: Int?,
        editorEnv: String?,
        executableResolver: (String) -> String?,
        processLauncher: (LaunchSpec) throws -> Void,
        workspaceOpener: (URL) -> Bool
    ) -> Bool {
        let expandedPath = (path as NSString).expandingTildeInPath
        if let spec = launchSpec(
            path: expandedPath,
            line: line,
            editorEnv: editorEnv,
            executableResolver: executableResolver
        ), !spec.isTerminalEditor {
            do {
                try processLauncher(spec)
                return true
            } catch {
                // Fall back to the macOS default handler if launching the editor binary fails.
            }
        }
        return workspaceOpener(URL(fileURLWithPath: expandedPath))
    }

    private static func isTerminalEditor(name: String, baseArgs: [String]) -> Bool {
        if terminalOnlyEditors.contains(name) {
            return true
        }
        if name == "emacsclient" {
            return baseArgs.contains { arg in
                arg == "-t" || arg == "-nw" || arg == "--tty"
            }
        }
        return false
    }

    private static func formattedTargetArguments(
        editorName: String,
        baseArgs: [String],
        path: String,
        line: Int?
    ) -> [String] {
        guard let line, line > 0 else {
            return [path]
        }
        if gotoLineEditors.contains(editorName) {
            if baseArgs.contains("--goto") || baseArgs.contains("-g") {
                return ["\(path):\(line)"]
            }
            return ["--goto", "\(path):\(line)"]
        }
        if colonLineEditors.contains(editorName) {
            return ["\(path):\(line)"]
        }
        if plusLineEditors.contains(editorName) {
            return ["+\(line)", path]
        }
        if dashLineFlagEditors.contains(editorName) {
            return ["--line", "\(line)", path]
        }
        return [path]
    }
}

/// Pure formatting and encoding helpers for inserting file references and worker actions
/// into Pcode's docked `prompt_toolkit` composer without clobbering draft text or
/// triggering accidental submit.
enum PCodeComposerInsertion {
    static let bracketedPasteStart = "\u{1b}[200~"
    static let bracketedPasteEnd = "\u{1b}[201~"

    /// Formats a prompt reference (such as `@src/auth.swift:L42-L58`) for inline insertion
    /// into the composer, optionally adding a leading space and always adding a trailing space
    /// so the user can keep typing immediately.
    static func formattedInsertion(reference: String, leadingSpace: Bool = true) -> String {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return leadingSpace ? " \(trimmed) " : "\(trimmed) "
    }

    /// Encodes `text` as UTF-8 wrapped in XTerm bracketed-paste sequences (`ESC[200~ ... ESC[201~`)
    /// so raw PTY writes into `prompt_toolkit` insert text safely (including newlines) without
    /// firing Enter/submit. Strips any embedded bracketed-paste control sequences to prevent breakout.
    static func bracketedPasteBytes(for text: String) -> Data {
        guard !text.isEmpty else { return Data() }
        var sanitized = text
        while true {
            let next = sanitized
                .replacingOccurrences(of: bracketedPasteEnd, with: "")
                .replacingOccurrences(of: bracketedPasteStart, with: "")
            if next == sanitized {
                break
            }
            sanitized = next
        }
        return Data("\(bracketedPasteStart)\(sanitized)\(bracketedPasteEnd)".utf8)
    }

    /// Prefill text asking the agent to stop a running background worker.
    static func workerStopPrompt(id: String, role: String) -> String {
        "Stop \(workerLabel(id: id, role: role))."
    }

    /// Prefill text asking the agent to send a message to a running worker.
    static func workerMessagePrompt(id: String, role: String, message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = workerLabel(id: id, role: role)
        if trimmed.isEmpty {
            return "Message \(label): "
        }
        return "Message \(label): \(trimmed)"
    }

    /// Prefill text asking the agent to answer a worker's pending `ask_parent` question.
    static func workerAnswerPrompt(id: String, role: String, answer: String) -> String {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = workerLabel(id: id, role: role)
        if trimmed.isEmpty {
            return "Answer \(label): "
        }
        return "Answer \(label): \(trimmed)"
    }

    private static func workerLabel(id: String, role: String) -> String {
        let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanID.isEmpty && !cleanRole.isEmpty && cleanRole.caseInsensitiveCompare(cleanID) != .orderedSame {
            return "worker \(cleanID) (\(cleanRole))"
        }
        if !cleanID.isEmpty {
            return "worker \(cleanID)"
        }
        if !cleanRole.isEmpty {
            return "worker (\(cleanRole))"
        }
        return "the worker"
    }
}
