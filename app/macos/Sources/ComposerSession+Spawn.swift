import Foundation

extension ComposerSession {
    /// The `pcode` arguments for spawning this pane's host.
    static func spawnArguments(
        resume: String?,
        trust: String?,
        fork: ForkSpawnOptions? = nil,
        taskID: String? = nil,
        isConductor: Bool = false,
        worktreeChoice: WorktreeChoice = .automatic,
        comparison: (id: String, model: String)? = nil
    ) -> [String] {
        var args = ["--host", trust.map { "--spawn-only=\($0)" } ?? "--spawn-only"]
        if isConductor {
            args.append("--conductor")
        }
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
