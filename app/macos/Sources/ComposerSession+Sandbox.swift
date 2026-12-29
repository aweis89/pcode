import Darwin
import Foundation

extension ComposerSession {
    /// Canonical absolute path matching `pcode.sandbox.real` (`~` expanded, symlinks resolved).
    static func canonicalSandboxPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Candidate project keys for this session in `sandbox.json["projects"]`, matching
    /// Python's `pcode.sandbox.project_key` (git main checkout root or session workspace).
    private func sandboxProjectKeys() -> Set<String> {
        var keys = Set<String>()
        let fm = FileManager.default
        for raw in [projectPath, state.workspace, directory].compactMap({ $0 }) where !raw.isEmpty {
            let canonical = Self.canonicalSandboxPath(raw)
            keys.insert(canonical)
            if let range = canonical.range(of: "/.worktrees/") {
                let mainCheckout = String(canonical[..<range.lowerBound])
                if !mainCheckout.isEmpty { keys.insert(Self.canonicalSandboxPath(mainCheckout)) }
            }
            // Walk up to the enclosing git repo root (and resolve linked-worktree `.git` files)
            // so sessions opened in subdirectories or external worktrees match `repo_scope`.
            var probe = URL(fileURLWithPath: canonical)
            for _ in 0..<12 {
                let dotGit = probe.appendingPathComponent(".git")
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
                    keys.insert(Self.canonicalSandboxPath(probe.path))
                    if !isDir.boolValue,
                       let text = try? String(contentsOf: dotGit, encoding: .utf8),
                       let line = text.split(whereSeparator: \.isNewline).first,
                       line.hasPrefix("gitdir:")
                    {
                        let rawGitDir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                        let gitDirURL = rawGitDir.hasPrefix("/")
                            ? URL(fileURLWithPath: rawGitDir)
                            : probe.appendingPathComponent(rawGitDir)
                        let resolved = gitDirURL.resolvingSymlinksInPath().standardizedFileURL.path
                        if let wtRange = resolved.range(of: "/.git/worktrees/") {
                            let mainRoot = String(resolved[..<wtRange.lowerBound])
                            if !mainRoot.isEmpty { keys.insert(Self.canonicalSandboxPath(mainRoot)) }
                        }
                    }
                    break
                }
                let parent = probe.deletingLastPathComponent()
                if parent.path == probe.path { break }
                probe = parent
            }
        }
        return keys
    }

    /// Revoke a persistent (`project` or `global`) write grant from `sandbox.json` and update
    /// live sandbox state immediately. `pcode.sandbox` reloads `sandbox.json` on every tool call.
    /// Session-only grants live in host memory and cannot be revoked here without a restart.
    @discardableResult
    func revokeSandboxWrite(
        _ path: String,
        scope: SandboxGrantScope,
        configURL: URL? = nil
    ) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, scope != .session, !sandboxState.locked else { return false }

        let targetURL: URL
        if let configURL {
            targetURL = configURL
        } else if !sandboxState.configPath.isEmpty {
            targetURL = URL(fileURLWithPath: sandboxState.configPath)
        } else {
            targetURL = Preferences.url()
                .deletingLastPathComponent()
                .appendingPathComponent("sandbox.json")
        }

        let targetCanonical = Self.canonicalSandboxPath(trimmed)
        let projectKeys = sandboxProjectKeys()
        let dir = targetURL.deletingLastPathComponent()
        let lockPath = targetURL.path + ".lock"
        let lockFD = Darwin.open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0 else { return false }
        defer { Darwin.close(lockFD) }
        var locked = flock(lockFD, LOCK_EX | LOCK_NB) == 0
        if !locked {
            for _ in 0..<15 {
                usleep(10_000)
                if flock(lockFD, LOCK_EX | LOCK_NB) == 0 {
                    locked = true
                    break
                }
            }
        }
        guard locked else { return false }
        defer { flock(lockFD, LOCK_UN) }

        guard FileManager.default.fileExists(atPath: targetURL.path),
              let existing = try? Data(contentsOf: targetURL),
              var data = try? JSONSerialization.jsonObject(with: existing) as? [String: Any]
        else { return false }

        switch scope {
        case .global:
            guard var write = data["write"] as? [String] else { return false }
            let before = write.count
            write.removeAll { Self.canonicalSandboxPath($0) == targetCanonical || $0 == trimmed }
            guard write.count != before else { return false }
            if write.isEmpty {
                data.removeValue(forKey: "write")
            } else {
                data["write"] = write
            }
        case .project:
            guard let projects = data["projects"] as? [String: Any] else { return false }
            var updatedProjects: [String: Any] = [:]
            var removedAny = false
            for (rawKey, rawValue) in projects {
                if projectKeys.contains(Self.canonicalSandboxPath(rawKey)),
                   let entries = rawValue as? [String]
                {
                    let filtered = entries.filter {
                        Self.canonicalSandboxPath($0) != targetCanonical && $0 != trimmed
                    }
                    if filtered.count != entries.count { removedAny = true }
                    if !filtered.isEmpty { updatedProjects[rawKey] = filtered }
                } else {
                    updatedProjects[rawKey] = rawValue
                }
            }
            guard removedAny else { return false }
            if updatedProjects.isEmpty {
                data.removeValue(forKey: "projects")
            } else {
                data["projects"] = updatedProjects
            }
        case .session:
            return false
        }

        guard let encoded = try? JSONSerialization.data(
            withJSONObject: data,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return false }
        var payload = encoded
        payload.append(0x0A)
        let tempURL = dir.appendingPathComponent(".sandbox.\(UUID().uuidString).tmp")
        let tempFD = Darwin.open(tempURL.path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
        guard tempFD >= 0 else { return false }
        let written: Bool = payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(tempFD, base.advanced(by: offset), remaining)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
                remaining -= n
            }
            return true
        }
        Darwin.close(tempFD)
        guard written, Darwin.rename(tempURL.path, targetURL.path) == 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }

        var optimistic = sandboxState
        switch scope {
        case .project:
            optimistic.projectGrants.removeAll { Self.canonicalSandboxPath($0) == targetCanonical || $0 == trimmed }
        case .global:
            optimistic.globalGrants.removeAll { Self.canonicalSandboxPath($0) == targetCanonical || $0 == trimmed }
        case .session:
            break
        }
        let stillGranted = optimistic.sessionGrants.contains { Self.canonicalSandboxPath($0) == targetCanonical }
            || optimistic.projectGrants.contains { Self.canonicalSandboxPath($0) == targetCanonical }
            || optimistic.globalGrants.contains { Self.canonicalSandboxPath($0) == targetCanonical }
        if !stillGranted && !projectKeys.contains(targetCanonical) {
            optimistic.writable.removeAll { Self.canonicalSandboxPath($0) == targetCanonical || $0 == trimmed }
        }
        var next = currentState
        next.sandbox = optimistic
        setState(next)
        showToast("Removed \(scope.label.lowercased()) write access: \(trimmed)")
        return true
    }

    /// Grant write access to an extra path for this session, this project, or globally.
    func allowSandboxWrite(_ path: String, scope: SandboxGrantScope = .session) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let command: String
        switch scope {
        case .session: command = "/allow-writes \(trimmed)"
        case .project: command = "/allow-writes --project \(trimmed)"
        case .global: command = "/allow-writes --global \(trimmed)"
        }
        send(.command(command, marksSent: false))
    }
}
