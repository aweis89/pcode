"""Read-only completion checks for session-attributed Git work on the board."""

from __future__ import annotations

import json
import os
import re
import subprocess
import time
from pathlib import Path

from pcode.board_evidence import Evidence
from pcode.session_paths import workspace_present
from pcode.worktree import BASE_FILE, OWNER_FILE

# Reflog actions that create a commit, whichever program ran Git. Checkouts,
# resets and fast-forwards only move to commits that already exist.
_CREATED = re.compile(
    r"(?:commit(?: \([^)]*\))*|cherry-pick|revert|am): (?!fast-forward$)"
    r"|(?:merge|pull)\b.*: Merge made by "
)
# These copy commits that may be someone else's.
_COPIED = re.compile(r"(?:rebase|pull)\b.*?\((?:pick|reword|edit|squash|fixup|continue)\): ")
_REBASE = re.compile(r"(?:rebase|pull)\b.*?\((start|finish|abort)\): ")


def github_repo(url: str) -> str | None:
    """Owner/name for a direct, credential-free GitHub remote URL."""
    match = re.fullmatch(
        r"(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)"
        r"([A-Za-z0-9-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?",
        url,
    )
    if match and match[1].split("/")[1] not in (".", ".."):
        return match[1]
    return None


class _Blocked(Exception):
    pass


class _Unverified(_Blocked):
    """Insufficient attribution, not evidence that delivery needs intervention."""


class _Pending(_Blocked):
    """Checks are still running; there's no decision to make yet."""


class _LandedGate(_Blocked):
    """The baseline already contains the work. Never offer another merge."""


class _Checks:
    def __init__(self, project: Path, facts: dict[tuple[object, ...], str] | None = None):
        self.project = project
        # See `fact`. A probe of several sessions passes one dict to all of them.
        self.facts = {} if facts is None else facts
        self.deadline = time.monotonic() + 15
        self.gh_token: str | None = None

    def run(self, *args: str, cwd: Path | None = None, stdin: str = "") -> str:
        remaining = self.deadline - time.monotonic()
        if remaining <= 0:
            raise _Blocked("Git verification timed out")
        env = dict(
            os.environ,
            GIT_TERMINAL_PROMPT="0",
            GIT_OPTIONAL_LOCKS="0",
            GIT_NO_REPLACE_OBJECTS="1",
            GIT_NO_LAZY_FETCH="1",
            GH_PROMPT_DISABLED="1",
        )
        for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GH_REPO"):
            env.pop(key, None)
        if args[0] == "gh" and self.gh_token:
            env.update(GH_TOKEN=self.gh_token, GH_HOST="github.com")
        try:
            result = subprocess.run(
                args,
                cwd=cwd or self.project,
                env=env,
                input=stdin.encode(),
                capture_output=True,
                timeout=min(remaining, 8),
                check=True,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            raise _Blocked(f"Could not verify {' '.join(args[:2])}") from exc
        # File names are bytes: an odd one must not cost the session its verdict.
        return result.stdout.decode(errors="surrogateescape").rstrip("\n")

    def git(self, *args: str, cwd: Path | None = None, stdin: str = "") -> str:
        return self.run("git", *args, cwd=cwd, stdin=stdin)

    def fact(self, *args: str, cwd: Path | None = None) -> str:
        """`git` for what a checkout is, not what is in it: asked once, then remembered.

        Never use it for a branch tip, a status or a log, which move under a probe.
        """
        key = (cwd or self.project, *args)
        if key not in self.facts:
            self.facts[key] = self.git(*args, cwd=cwd)
        return self.facts[key]

    def verify_workspace(
        self,
        workspace: Path,
        commits: list[str],
        paths: set[str],
        unscoped: bool,
        *,
        merged: bool = False,
    ) -> tuple[list[str], str | None]:
        paths = {str(Path(p)) for p in paths}
        try:
            workspace.stat()
        except FileNotFoundError:
            # Removed worktrees can still be verified against the project's history.
            return self.verify_commits(commits, paths), None
        common = ("rev-parse", "--path-format=absolute", "--git-common-dir")
        if self.fact(*common, cwd=workspace) != self.fact(*common):
            raise _Blocked("Workspace is not in this repository")
        top = ("rev-parse", "--show-toplevel")
        root = self.fact(*top, cwd=workspace)
        shared = root == self.fact(*top)
        prefix = self.fact("rev-parse", "--show-prefix", cwd=workspace)
        relative = {prefix + path for path in paths}
        scope = sorted(paths) if shared and not unscoped else []
        status = self.git(
            "--literal-pathspecs",
            "status",
            "--porcelain",
            "--no-renames",
            "-z",
            "--untracked-files=all",
            "--ignore-submodules=none",
            "--",
            *scope,
            cwd=workspace,
        )
        dirty = set()
        if status:
            if not shared or (paths and not unscoped):
                raise _Blocked("Uncommitted changes remain in the workspace")
            # Match both sides of renames as separate repo-relative paths (XY path\0).
            dirty = {entry[3:] for entry in status.split("\0") if entry}
            if not dirty.isdisjoint(relative):
                raise _Blocked("Uncommitted changes remain in the workspace")
        head = None if shared else self.git("rev-parse", "HEAD", cwd=workspace)
        # Check shell-only paths too. Missing receipts should stay unverified
        # even when another session has unrelated edits in the shared checkout.
        verified = self.verify_commits(commits, relative, dirty)
        # Only the merged-delivery check may proceed with unrelated edits. Never
        # offer a review or merge from an unscoped dirty checkout.
        if dirty and not paths:
            # It edited no file here, so these are most likely another session's.
            raise _Unverified("Uncommitted changes here could not be tied to this session")
        if dirty and not merged:
            raise _Blocked("Uncommitted changes remain in the workspace")
        return verified, head

    def _worktree_file(self, workspace: Path, name: str) -> str:
        """Pcode's note in a linked worktree's Git directory; "" elsewhere."""
        if not workspace.is_dir():
            return ""
        try:
            paths = self.fact(
                "rev-parse",
                "--path-format=absolute",
                "--git-dir",
                "--git-common-dir",
                cwd=workspace,
            ).splitlines()
            if len(paths) != 2 or paths[0] == paths[1]:
                return ""
            return (Path(paths[0]) / name).read_text(encoding="utf-8").strip()
        except _Blocked, OSError, ValueError:
            return ""

    def own_commits(
        self,
        session_id: str,
        workspace: Path,
        recorded: list[str],
        turns: tuple[tuple[float, float], ...],
    ) -> list[str]:
        """The session's commits, oldest first, however they were made.

        A commit the reflog of a worktree the session owns dates to one of the
        session's turns is the session's: made by a script, an alias or an app,
        and whoever it names as the author. Commits made between turns aren't
        claimed, nor are their rebased copies. Elsewhere only receipts count.
        """
        if not turns or session_id not in self._worktree_file(workspace, OWNER_FILE).split():
            return recorded
        try:
            log = self.git(
                "log",
                "-g",
                "-512",
                "--date=unix",
                "--format=%H%x00%gd%x00%at %ae%x00%gs",
                "HEAD",
                "--",
                cwd=workspace,
            )
            made: dict[str, str] = {}  # Commit to author stamp, which rewriting keeps.
            replaced: set[str] = set()
            foreign: set[str] = set()
            rebasing = False
            resets: list[tuple[str, str]] = []
            previous = ""
            for line in reversed(log.splitlines()):
                oid, selector, author, action = line.split("\0", 3)
                when = re.search(r"@\{(\d+)\}$", selector)
                if step := _REBASE.match(action):
                    rebasing = step[1] == "start"
                    if rebasing and previous:
                        resets.append((previous, oid))
                # Git keeps whole seconds; the turn's own times are finer.
                if when and any(int(start) <= int(when[1]) <= end for start, end in turns):
                    copied = _COPIED.match(action)
                    if copied or _CREATED.match(action):
                        # A rebase can replay anyone's commits, and resolving its
                        # conflict with `git commit` restamps the author.
                        if (copied or rebasing) and author not in made.values():
                            foreign.add(oid)
                        else:
                            made.pop(oid, None)
                            made[oid] = author
                    if action.startswith("commit (amend)"):
                        replaced.add(previous)
                    elif action.startswith("reset: ") and previous not in ("", oid):
                        resets.append((previous, oid))
                previous = oid
            recorded = [c for c in recorded if not any(o.startswith(c.lower()) for o in foreign)]
            if not made:
                return recorded
            unreachable = set(
                self.git(
                    "rev-list", *made, "--not", "HEAD", "--branches", "--remotes", cwd=workspace
                ).splitlines()
            )
            discarded: set[str] = set()
            for old, new in resets[-16:] if unreachable.intersection(made) else ():
                discarded.update(self.git("rev-list", "-n", "512", old, "--not", new).splitlines())
            # Drop only what was amended, rebased, or reset and then redone. A deleted
            # branch, a detached commit or one reset after a push may be work that
            # never landed, or that was squashed.
            live = {author for oid, author in made.items() if oid not in unreachable}
            kept = [
                oid
                for oid, author in made.items()
                if oid not in unreachable or not (oid in replaced or author in live)
            ]
            # Newest first: only later work can have redone a discarded commit.
            order, kept, later = kept, [], []
            for oid in reversed(order):
                if oid in discarded & unreachable and self.touched([oid]) <= self.touched(later):
                    continue
                kept.insert(0, oid)
                later.append(oid)
        except _Blocked, ValueError:
            return recorded
        # An unambiguous reflog entry replaces its abbreviated receipt.
        return [c for c in recorded if not any(oid.startswith(c.lower()) for oid in made)] + kept

    def touched(self, commits: list[str]) -> set[str]:
        if not commits:
            return set()
        names = ("--name-only", "--no-renames", "--diff-merges=first-parent", "-z", "--format=")
        return set(self.git("show", *names, *commits, "--").split("\0")) - {""}

    def session_merges(self, session_id: str, candidates: tuple[str, ...]) -> list[str]:
        """Confirm actual merges of this session's branch, not unrelated log output."""
        if not re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f-]+)?", session_id):
            return []
        subject = f"Merge branch 'pcode-{session_id[:8]}'"
        merges = []
        for oid in candidates[-16:]:
            if not re.fullmatch(r"[0-9a-f]{7,40}", oid):
                continue
            try:
                row = self.git("show", "-s", "--format=%H %P%x00%s", oid, "--")
            except _Blocked:
                continue
            ids, _, title = row.partition("\0")
            parts = ids.split()
            if (
                len(parts) == 3
                and parts[0].startswith(oid)
                and (title == subject or title.startswith(subject + " into "))
            ):
                merges.append(parts[0])
        return merges

    def session_fast_forward(
        self, session_id: str, start: str, candidate: str, baseline: object, paths: list[str]
    ) -> list[str]:
        """Recover quiet commits only from an uninterrupted series of session merges."""
        if (
            not re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f-]+)?", session_id)
            or not re.fullmatch(r"[0-9a-f]{40}", start)
            or not re.fullmatch(r"[0-9a-f]{7,40}", candidate)
            or not isinstance(baseline, str)
        ):
            return []
        ref = f"refs/heads/{self.baseline(baseline)}"
        tip = self.git("rev-parse", "--verify", f"{candidate}^{{commit}}")
        if not tip.startswith(candidate) or not self.contains(ref, [tip]):
            return []

        # A fast-forward leaves no merge commit. Require the baseline's own
        # reflog to identify every advance back to the saved session start.
        # Missing/expired entries, intervening work or a nonlinear range fail closed.
        message = f"merge pcode-{session_id[:8]}: Fast-forward"
        # `git reflog show` omits old OIDs. Adjacent displayed entries need
        # not connect after reflog expiry or deletion. Read only the bounded
        # tail of a file-backed log; other backends lack this proof.
        path = Path(self.git("rev-parse", "--path-format=absolute", "--git-path", f"logs/{ref}"))
        if not path.is_file() or path.is_symlink():
            return []
        with path.open("rb") as stream:
            offset = max(0, stream.seek(0, os.SEEK_END) - 256 * 1024)
            stream.seek(offset)
            if offset:
                stream.readline(256 * 1024)
            log = stream.read(256 * 1024).splitlines()[-512:]
        advances = []
        expected = tip.encode()
        for raw in reversed(log):
            header, _, action = raw.partition(b"\t")
            old, new, _ = header.split(b" ", 2)
            if not advances and new != expected:
                continue
            if new != expected or action != message.encode():
                return []
            advances.append(new.decode())
            expected = old
            if expected == start.encode():
                break
        else:
            return []
        rows = self.git("rev-list", "--parents", "-n", "65", f"{start}..{tip}").splitlines()
        commits = []
        expected = tip
        for row in rows:
            parts = row.split()
            if len(parts) != 2 or parts[0] != expected:
                return []
            commits.append(expected)
            expected = parts[1]
        history = iter(commits)
        if expected != start or len(commits) > 64 or any(oid not in history for oid in advances):
            return []
        changed = self.git("diff", "--no-renames", "--name-only", "-z", start, tip, "--")
        if not set(paths).issubset(changed.split("\0")):
            return []
        return commits[::-1]

    def verify_commits(
        self, commits: list[str], paths: set[str], dirty: set[str] | None = None
    ) -> list[str]:
        if not commits:
            raise _Unverified("No commit could be attributed to this session")
        shas = list(dict.fromkeys(commits))
        if not all(re.fullmatch(r"[0-9a-fA-F]{7,64}", sha) for sha in shas):
            raise _Blocked("Invalid session commit ID")
        # One process each for all the commits: the app repeats this for every
        # settled session, and a long one can have hundreds.
        verified = self.git(
            "cat-file",
            "--batch-check=%(objectname)",
            stdin="".join(f"{sha}^{{commit}}\n" for sha in shas),
        ).splitlines()
        # A missing or ambiguous ID answers with the name asked for and a word.
        if len(verified) != len(shas) or not all(
            re.fullmatch(r"[0-9a-f]+", oid) and oid.startswith(sha.lower())
            for sha, oid in zip(shas, verified, strict=True)
        ):
            raise _Blocked("Invalid session commit ID")
        if paths or dirty:
            changed = self.git(
                "diff-tree",
                "--stdin",
                "--root",
                "--diff-merges=first-parent",
                "--no-commit-id",
                "--name-only",
                "--no-renames",
                "-r",
                "-z",
                stdin="".join(f"{oid}\n" for oid in verified),
            )
            touched = set(changed.split("\0"))
            # Include files changed only through shell commands, not just edit events.
            if dirty and not dirty.isdisjoint(touched):
                raise _Blocked("Uncommitted changes remain in the workspace")
            if missing := paths - touched:
                raise _Unverified(f"Session commits do not cover {min(missing)}")
        return verified

    def baseline(self, name: str, workspace: Path | None = None) -> str:
        """The branch work lands on: `name`, else the one its worktree was made from.

        `origin/HEAD` is the last resort. A repository can default to `master`
        and land its work on `dev`.
        """
        if name in ("", "auto") and workspace:
            made_from = self._worktree_file(workspace, BASE_FILE)
            if made_from and self.git(
                "for-each-ref", "--format=%(refname)", f"refs/heads/{made_from}"
            ) == (f"refs/heads/{made_from}"):
                return made_from
        if name in ("", "auto"):
            default = self.fact("for-each-ref", "--format=%(symref)", "refs/remotes/origin/HEAD")
            if default:
                name = default.removeprefix("refs/remotes/origin/")
            else:
                branches = self.git(
                    "for-each-ref", "--format=%(refname)", "refs/heads"
                ).splitlines()
                name = next((b for b in ("main", "master") if f"refs/heads/{b}" in branches), "")
        if not name:
            raise _Blocked("Set a baseline branch for this project")
        self.fact("check-ref-format", f"refs/heads/{name}")
        return name

    def clean_others(self, others: tuple[tuple[str, tuple[str, ...]], ...]) -> None:
        """Edits made through a sibling worktree must be committed there too."""
        for root, paths in others[:16]:
            tree = Path(root)
            try:
                tree.stat()
            except FileNotFoundError:
                continue  # Removed: its commits, if any, are verified elsewhere.
            common = ("rev-parse", "--path-format=absolute", "--git-common-dir")
            if self.fact(*common, cwd=tree) != self.fact(*common):
                raise _Blocked("Edited worktree is not in this repository")
            status = self.git(
                "--literal-pathspecs",
                "status",
                "--porcelain",
                "-z",
                "--untracked-files=all",
                "--",
                *paths,
                cwd=tree,
            )
            if status:
                raise _Blocked(f"Uncommitted changes remain in {tree.name}")

    def integrated(self, integrations: tuple[tuple[str, str], ...]) -> list[str]:
        """Commits of isolated worker results this session merged, oldest first.

        Each receipt names a recorded base and head. An unbounded or rewritten
        range proves nothing, so it contributes no commits.
        """
        commits: list[str] = []
        for base, head in integrations[-8:]:
            if not all(re.fullmatch(r"[0-9a-f]{40}(?:[0-9a-f]{24})?", oid) for oid in (base, head)):
                continue
            try:
                rows = self.git("rev-list", "--reverse", "--max-count=65", f"{base}..{head}")
            except _Blocked:
                continue
            found = rows.splitlines()
            if 0 < len(found) <= 64 and found[-1] == head:
                commits.extend(oid for oid in found if oid not in commits)
        return commits

    def contains(self, tip: str, commits: list[str]) -> bool:
        return not self.git("rev-list", "--max-count=1", *commits, "--not", tip)

    def _landed_receipts(self, tip: str, commits: list[str]) -> list[str] | None:
        """Map rewritten receipts to exact changes, only for automatic merged checks.

        Rebase/cherry-pick normally preserves the author timestamp. Use that as a
        bounded lookup, not proof: compare every old/new blob, mode and path. Git's
        patch-id alone ignores whitespace, which can change program behavior.
        """
        # Limit traversal on diverged histories. The caller rechecks containment
        # of the entire translated list, so truncation cannot count as delivery.
        missing = set(commits).intersection(
            self.git("rev-list", "--max-count=256", *commits, "--not", tip).splitlines()
        )
        if not missing or len(missing) > 16:
            return None
        candidates: dict[str, list[str]] = {}
        for line in self.git(
            "log", "-512", "--no-merges", "--format=%H %at", tip, "--not", *missing, "--"
        ).splitlines():
            oid, timestamp = line.split()
            candidates.setdefault(timestamp, []).append(oid)

        def delta(oid: str) -> str:
            return self.git(
                "diff-tree", "-r", "-z", "--no-renames", "--no-abbrev", "--no-commit-id", oid, "--"
            )

        replacements = {}
        for oid in missing:
            info = self.git("show", "-s", "--format=%at %P", oid, "--").split()
            if len(info) != 2:  # No root or merge receipts.
                return None
            options = candidates.get(info[0], [])
            if not options or len(options) > 16 or not (change := delta(oid)):
                return None
            matches = [other for other in options if delta(other) == change]
            if len(matches) != 1 or matches[0] in replacements.values():
                return None
            replacements[oid] = matches[0]
        return [replacements.get(oid, oid) for oid in commits]

    def squashes(self, tree: str, parent: str, head: str) -> bool:
        """Whether a commit with this tree and parent is what merging `head` there gives."""
        try:
            return tree == self.git("merge-tree", "--write-tree", "--no-messages", parent, head)
        except _Blocked:
            return False  # Conflicts: resolved by hand, so nothing to compare.

    def _squashed(self, tip: str, commits: list[str]) -> list[str] | None:
        """Map each unmerged branch of `commits` to the baseline commit that squashed it.

        That is a commit which is exactly what merging the branch into its parent
        gives. It need not match the branch's own diff: the baseline may have
        moved in between. Checking history, not just the tip, still finds it once
        later work has rewritten the same lines. A squash older than the branch
        can't have its latest commit, which may undo what the squash landed.
        """
        missing = self.git("rev-list", "--max-count=65", *commits, "--not", tip).splitlines()
        if len(missing) > 64:
            return None
        outstanding = [oid for oid in commits if oid in missing]
        landed = [oid for oid in commits if oid not in missing]
        for head in self.git("merge-base", "--independent", *outstanding).splitlines():
            base = self.git("merge-base", tip, head)
            made = int(self.git("show", "-s", "--format=%ct", head, "--"))
            names = ("diff", "--no-renames", "--name-only", "-z", base, head, "--")
            paths = [path for path in self.git(*names).split("\0") if path]
            if not paths or len(paths) > 512:  # Undone work changes nothing, but never landed.
                return None
            log = (
                "log",
                "-32",
                "--no-merges",
                "--format=%ct %H %T %P",
                f"{base}..{tip}",
                "--",
                *paths,
            )
            for line in self.git("--literal-pathspecs", *log).splitlines():
                when, oid, tree, parent = line.split()
                if int(when) < made:
                    continue
                if self.squashes(tree, parent, head):
                    landed.append(oid)
                    break
            else:
                return None
        return landed

    def pushed(self, commits: list[str], branch: str | None) -> None:
        # A stale tracking ref alone isn't proof. Compare it with the live origin.
        live = self.git("ls-remote", "--heads", "origin").splitlines()
        local = self.git(
            "for-each-ref", "--format=%(objectname) %(refname)", "refs/remotes/origin", "refs/heads"
        ).splitlines()
        known = {line.split()[0] for line in local} | set(commits)
        for line in live:
            oid, ref = line.split("\t")
            if branch and ref != f"refs/heads/{branch}":
                continue
            if oid in known and self.contains(oid, commits):
                return
        raise _Blocked("Session commits not verified on origin; push or fetch and retry")

    def github_origin(self, *, required: bool = True) -> str:
        """Return origin's owner/name, never gh's inferred upstream or default repo."""
        if "origin" in self.git("remote").splitlines():
            url = self.git("remote", "get-url", "origin")
            if repo := github_repo(url):
                return repo
        if required:
            raise _Blocked("Expected a GitHub.com origin")
        return ""

    def gh(self, *args: str) -> list[dict[str, object]]:
        data = json.loads(self.run("gh", *args))
        if not isinstance(data, list) or not all(isinstance(row, dict) for row in data):
            raise _Blocked("Invalid GitHub response")
        return data

    def ci(self, tip: str, *, repo: str = "") -> None:
        runs = self.gh(
            "run",
            "list",
            "--repo",
            repo or f"github.com/{self.github_origin()}",
            "--commit",
            tip,
            "--limit",
            "100",
            "--json",
            "headSha,status,conclusion",
        )
        pending = False
        message = f"CI not verified on {tip[:10]}"
        if not runs or len(runs) >= 100:
            raise _Blocked(message)
        for run in runs:
            if run.get("headSha") != tip:
                raise _Blocked(message)
            if run.get("status") in ("in_progress", "queued", "pending", "requested", "waiting"):
                pending = True
            elif run.get("status") != "completed" or run.get("conclusion") != "success":
                raise _Blocked(message)
        if pending:
            raise _Pending(f"CI running on {tip[:10]}")

    def _landed_gates(
        self, tip: str, commits: list[str], branch: str, policy: dict[str, object]
    ) -> str:
        try:
            if policy.get("requirePush"):
                self.pushed(commits, branch)
            if policy.get("requireCI"):
                self.ci(tip)
        except _Blocked as exc:
            raise _LandedGate(f"Merged into {branch}; {exc}") from exc
        return f"Merged into {branch}"

    def _branch_landings(self, name: str, base: str, since: float) -> list[tuple[int, str, str]]:
        """When the baseline's own reflog says it merged branch `name`: (time, old, new)."""
        log = self.git("log", "-g", "-4096", "--date=unix", "--format=%H%x00%gd%x00%gs", base, "--")
        rows = [line.split("\0", 2) for line in log.splitlines()]
        found = []
        for (new, selector, action), (old, _, _) in zip(rows, rows[1:]):
            when = re.search(r"@\{(\d+)\}$", selector)
            # Git keeps whole seconds; session times are finer.
            if when and int(when[1]) >= int(since) and action.startswith(f"merge {name}: "):
                found.append((int(when[1]), old, new))
        return found

    def _landed_paths(self, old: str, new: str) -> set[str]:
        """Files the commits a merge brought in changed themselves.

        A merge commit among them counts only for what differs from every parent:
        the rest is the other branch's work.
        """
        names = ("--name-only", "--no-renames", "--diff-merges=combined", "-z", "--format=")
        return set(self.git("log", *names, f"{old}..{new}", "--").split("\0")) - {""}

    def _ignored(self, paths: set[str]) -> set[str]:
        """Those of `paths` Git ignores: scratch files that no delivery could include."""
        if not paths:
            return set()
        try:
            # Unusual names come back quoted, so they never match and still count.
            quiet = ("-c", "core.quotepath=false")
            return paths & set(self.git(*quiet, "check-ignore", "--", *sorted(paths)).splitlines())
        except _Blocked:
            return set()  # Git exits 1 when it ignores none of them.

    def session_landed(
        self, session_id: str, session: Evidence, policy: dict[str, object]
    ) -> str | None:
        """Whether the baseline merged the session's own branch after its last change.

        For when individual commits can't be attributed: made quietly, by a
        worker, or in a worktree since removed. The branch is named after the
        session, so the baseline's record of merging it needs no attribution.
        The merges must cover every edited file, and anything outstanding (a dirty
        checkout, a branch or HEAD past the merge, a recorded commit that isn't
        there) leaves the work unproven, as does anything that can't be checked.
        """
        if not re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f-]+)?", session_id) or not session.turns:
            return None
        try:
            found = self._session_landings(session_id, session, policy)
        except _Blocked:
            return None
        return self._landed_gates(*found, policy) if found else None

    def _session_landings(
        self, session_id: str, session: Evidence, policy: dict[str, object]
    ) -> tuple[str, list[str], str] | None:
        name = f"pcode-{session_id[:8]}"
        branch = self.baseline(str(policy.get("baseline", "auto")), session.workspace)
        landings = self._branch_landings(name, f"refs/heads/{branch}", session.turns[0][0])
        changed = session.changed_at
        if not landings or (session.paths and changed is None):
            return None
        if changed is not None and landings[0][0] + 1 <= changed:
            return None
        missing = set(session.paths) - set(session.withdrawn)
        for _, old, new in landings:
            missing -= self._landed_paths(old, new)
        if missing - self._ignored(missing):
            return None
        self.clean_others(session.others)
        commits = [new for _, _, new in landings] + session.commits
        commits += [head for _, head in session.integrations]
        if left := self.git("for-each-ref", "--format=%(objectname)", f"refs/heads/{name}"):
            commits.append(left)
        if workspace_present(session.workspace):
            top = ("rev-parse", "--show-toplevel")
            shared = self.git(*top, cwd=session.workspace) == self.git(*top)
            # Other sessions' edits in the shared checkout say nothing about this one.
            scope = session.paths if shared else []
            status = ("--literal-pathspecs", "status", "--porcelain", "--untracked-files=all")
            if (scope or not shared) and self.git(*status, "--", *scope, cwd=session.workspace):
                return None
            if not shared:
                commits.append(self.git("rev-parse", "HEAD", cwd=session.workspace))
        tip = self.git("rev-parse", "--verify", f"refs/heads/{branch}^{{commit}}")
        return (tip, commits, branch) if self.contains(tip, commits) else None

    def check(
        self,
        workspace: Path,
        commits: list[str],
        paths: set[str],
        policy: dict[str, object],
        unscoped: bool,
    ) -> str:
        mode = policy.get("requirement", "merged")
        if mode == "manual":
            raise _Blocked("Manual completion required")
        if mode not in ("committed", "pushed", "pr", "merged"):
            raise _Blocked("Unknown completion requirement")
        if any(not isinstance(policy.get(k, False), bool) for k in ("requirePush", "requireCI")):
            raise _Blocked("Invalid completion policy")
        if any(not p or Path(p).is_absolute() or ".." in Path(p).parts for p in paths):
            raise _Blocked("Invalid session path")
        verified, head = self.verify_workspace(
            workspace, commits, paths, unscoped, merged=mode == "merged"
        )
        # A later commit may lack a recorded receipt. In a dedicated worktree,
        # don't call the session merged or pushed while its tip is still outstanding.
        extra_tip = head if head and head != verified[-1] else None
        if extra_tip:
            verified.append(extra_tip)
        tip = verified[-1]
        branch = None
        if mode in ("merged", "pr"):
            name = policy.get("baseline", "auto")
            if not isinstance(name, str):
                raise _Blocked("Invalid baseline branch")
            branch = self.baseline(name, workspace)
        if mode == "merged":
            tip = self.git("rev-parse", "--verify", f"refs/heads/{branch}^{{commit}}")
            if not self.contains(tip, verified):
                # Never infer delivery of an unrecorded worktree tip by similarity.
                if extra_tip and not self.contains(tip, [extra_tip]):
                    raise _Blocked(f"Worktree tip not merged into {branch}")
                landed = self._landed_receipts(tip, verified) or self._squashed(tip, verified)
                if not landed or not self.contains(tip, landed):
                    raise _Blocked(f"Session commits not merged into {branch}")
                verified = landed
            return self._landed_gates(tip, verified, branch, policy)
        elif not self.contains(tip, verified):
            raise _Blocked("Session commits not all included in the latest commit")
        if mode == "committed" and self.git("rev-list", "--max-count=1", tip, "--not", "--all"):
            raise _Blocked("Session commit is no longer reachable from a Git ref")
        if mode == "pushed" or policy.get("requirePush"):
            self.pushed(verified, None)
        repo = ""
        if mode == "pr":
            assert branch is not None
            repo = f"github.com/{self.github_origin()}"
            prs = self.gh(
                "pr",
                "list",
                "--repo",
                repo,
                "--base",
                branch,
                "--state",
                "all",
                "--limit",
                "100",
                "--json",
                "headRefOid,baseRefName,state",
            )
            if not any(
                pr.get("headRefOid") == tip
                and pr.get("baseRefName") == branch
                and pr.get("state") in ("OPEN", "MERGED")
                for pr in prs
            ):
                raise _Blocked(f"No verified pull request into {branch} for {tip[:10]}")
        if policy.get("requireCI"):
            self.ci(tip, repo=repo)
        return {
            "pr": f"PR opened into {branch}",
            "committed": f"Committed {tip[:8]}",
            "pushed": "Pushed to origin",
        }[str(mode)]


def completion_reason(
    project: Path,
    workspace: Path,
    commits: list[str],
    paths: list[str],
    policy: dict[str, object],
    *,
    unscoped: bool = False,
    session_id: str = "",
    merge_candidates: tuple[str, ...] = (),
    withdrawn: tuple[str, ...] = (),
    start_commit: str | None = None,
    report_gates: bool = False,
    integrations: tuple[tuple[str, str], ...] = (),
    others: tuple[tuple[str, tuple[str, ...]], ...] = (),
) -> str | None:
    """Return a positive completion reason only when all checks succeeded."""
    try:
        checks = _Checks(project)
        checks.clean_others(others)
        if integrations:
            commits = commits + [c for c in checks.integrated(integrations) if c not in commits]
        if policy.get("requirement", "merged") == "merged" and merge_candidates and paths:
            merges = checks.session_merges(session_id, merge_candidates)
            if merges and withdrawn and not workspace_present(workspace):
                paths = [path for path in paths if path not in withdrawn]
            if paths:
                commits = commits + merges
            if (
                not commits
                and start_commit
                and len(merge_candidates) == 1
                and not workspace_present(workspace)
                and paths
            ):
                commits = checks.session_fast_forward(
                    session_id,
                    start_commit,
                    merge_candidates[0],
                    policy.get("baseline", "auto"),
                    paths,
                )
        if not commits:
            return None
        return checks.check(workspace, commits, set(paths), policy, unscoped)
    except _LandedGate as exc:
        if report_gates:
            if isinstance(exc.__cause__, _Pending):
                raise _Pending(str(exc)) from exc
            raise
        return None
    except _Blocked, OSError, ValueError, TypeError:
        return None
