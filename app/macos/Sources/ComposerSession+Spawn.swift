import Foundation

extension ComposerSession {
    enum SpawnResult: Equatable {
        case host(id: String, socket: String, log: String, pid: Int32, existing: Bool)
        case trust(key: String, code: [String])
        /// The session's worktree and its `project` folder were both deleted.
        case missingProject(String, message: String)
        case error(String)
    }

    /// What `pcode --host --spawn-only` printed: its last JSON line (a login shell may
    /// print other things first).
    static func parseSpawnOutput(_ output: String, stderr: String = "", status: Int32 = 0) -> SpawnResult {
        let objects = output.split(whereSeparator: \.isNewline).reversed().lazy.compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        }
        guard let obj = objects.first else {
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty { return .error("pcode exited (\(status)) without starting a session host.") }
            return .error(String(detail.suffix(600)))
        }
        if let error = obj["error"] as? String {
            if let project = obj["missing_project"] as? String {
                return .missingProject(project, message: error)
            }
            return .error(error)
        }
        if let trust = obj["trust"] as? [String: Any] {
            return .trust(key: (trust["key"] as? String) ?? "", code: (trust["code"] as? [String]) ?? [])
        }
        guard let id = obj["id"] as? String, let socket = obj["socket"] as? String else {
            return .error("pcode did not say where its session host is.")
        }
        return .host(
            id: id, socket: socket, log: (obj["log"] as? String) ?? "",
            pid: Int32((obj["pid"] as? Int) ?? 0), existing: (obj["existing"] as? Bool) ?? false)
    }

    /// Where to run `pcode --spawn-only`. A session worktree can be removed while its
    /// pane stays open (hibernation, or the host leaving an untouched one), and
    /// `posix_spawn` cannot `chdir` into a missing directory, so Reopen would fail
    /// before pcode runs. pcode recreates the worktree itself from the session's
    /// record; it only needs to start somewhere: the project, else the nearest
    /// directory still there, else home.
    static func spawnDirectory(
        _ directory: String, projectPath: String?, fileManager: FileManager = .default
    ) -> String {
        func isDir(_ path: String) -> Bool {
            var flag: ObjCBool = false
            return fileManager.fileExists(atPath: path, isDirectory: &flag) && flag.boolValue
        }
        if isDir(directory) { return directory }
        if let projectPath, !projectPath.isEmpty, isDir(projectPath) { return projectPath }
        var path = directory as NSString
        while path.length > 1 {
            path = path.deletingLastPathComponent as NSString
            if isDir(path as String) { return path as String }
        }
        return NSHomeDirectory()
    }

    /// The `pcode` arguments for spawning this pane's host.
    static func spawnArguments(
        resume: String?,
        trust: String?,
        fork: ForkSpawnOptions? = nil,
        taskID: String? = nil,
        isConductor: Bool = false,
        worktreeChoice: WorktreeChoice = .automatic,
        comparison: (id: String, model: String)? = nil,
        recreateProject: Bool = false
    ) -> [String] {
        var args = ["--host", trust.map { "--spawn-only=\($0)" } ?? "--spawn-only"]
        if isConductor {
            args.append("--conductor")
        }
        if recreateProject { args.append("--recreate-project") }
        if let fork {
            args += ["-c", fork.sourceSessionID, "--fork"]
            if fork.worktree { args.append("--worktree") }
            if let turnID = fork.turnID, !turnID.isEmpty {
                args += ["--fork-turn", turnID]
            }
            if fork.keepsRunningTurn { args.append("--fork-keep-turn") }
        } else if let resume {
            args += ["-c", resume]
        } else if let taskID, !taskID.isEmpty {
            args += ["--task", taskID]
        } else if let comparison {
            // Read-only, so its models can share the checkout they were asked about.
            args += ["--comparison", comparison.id, "--no-worktree"]
            if !comparison.model.isEmpty { args += ["--model", comparison.model] }
        } else if !isConductor {
            switch worktreeChoice {
            case .automatic: break
            case .new: args.append("--worktree")
            case .main: args.append("--no-worktree")
            }
        }
        return args
    }
}
