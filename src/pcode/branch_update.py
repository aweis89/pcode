"""Bring a checkout's branch up to date with its base, for Pcode.app's branch list.

The opposite direction of `/worktree merge`: the base's commits come into the branch, and
the base itself never moves. It merges rather than rebases, since the branch may be pushed
already, and a merge that conflicts is undone, so a checkout other sessions share is never
left halfway.
"""

import json
import subprocess
from pathlib import Path

from pcode import worktree as wt
from pcode.trust import is_folder_trusted


def _branch(path: Path) -> str:
    return wt._git(path, "symbolic-ref", "--quiet", "--short", "HEAD", check=False).stdout.strip()


def _exists(path: Path, ref: str) -> bool:
    return not wt._git(path, "show-ref", "--quiet", "--verify", ref, check=False).returncode


def base_branch(path: Path) -> str:
    """The branch this checkout's work goes to, or "" when nothing says."""
    if linked := wt.describe(path):
        return wt.recorded_base(linked) or wt.mainline_branch(linked.main)
    head = wt._git(
        path, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD", check=False
    ).stdout.strip()
    names = [head.removeprefix("origin/")] if head else []
    for name in [*names, "main", "master"]:
        if _exists(path, f"refs/heads/{name}") or _exists(path, f"refs/remotes/origin/{name}"):
            return name
    return ""


def _source(path: Path, base: str, *, published: bool) -> str:
    """The ref to merge: the base's remote copy, or the local one when that is ahead of it.

    With `published`, always the remote's: an open pull request would otherwise show the
    local base's unpushed commits as its own.
    """
    local = f"refs/heads/{base}"
    tracked = wt.tracking_ref(path, base)
    if tracked is None:
        return local if _exists(path, local) else ""
    remote = tracked[1]
    if published or _branch(path) == base or not _exists(path, local):
        return remote
    ahead = wt._git(path, "merge-base", "--is-ancestor", remote, local, check=False)
    return local if ahead.returncode == 0 else remote


def status(path: Path, base: str = "") -> dict[str, object]:
    """The branch, its base, and how far apart they are as last fetched. No network."""
    branch = _branch(path)
    published = bool(base)
    base = base or base_branch(path)
    source = _source(path, base, published=published) if base else ""
    ahead = behind = 0
    if branch and source:
        counts = wt._git(path, "rev-list", "--left-right", "--count", f"HEAD...{source}")
        ahead, behind = map(int, counts.stdout.split())
    return {
        "branch": branch,
        "base": base if source else "",
        "ahead": ahead,
        "behind": behind,
        "dirty": wt.is_dirty(path),
        # Whether a pull request into the base is possible.
        "remote": bool(base) and wt.tracking_ref(path, base) is not None,
    }


def _base(path: Path, base: str) -> str:
    if name := base or base_branch(path):
        return name
    raise wt.WorktreeError(f"Could not tell which branch {_branch(path)} is based on.")


def fetch(path: Path, base: str = "") -> None:
    """Update the remote's copy of the base. Apart from `merge`, so that the app can check
    once more that nobody is working here after what may be a slow request.
    """
    base = _base(path, base)
    tracked = wt.tracking_ref(path, base)
    if tracked and not wt._fetch(path, tracked[0], base):
        # Merging what was fetched last would look like being up to date.
        raise wt.WorktreeError(f"Could not fetch {base} from {tracked[0]}.")


def merge(path: Path, branch: str, base: str = "") -> str:
    """Merge the base into `branch`, the one the user saw. Raises with nothing changed."""
    from pcode.task_worktrees import parent_operation

    linked = wt.describe(path)
    top = Path(wt._git(path, "rev-parse", "--show-toplevel").stdout.strip()).resolve()
    with parent_operation(top, linked.main if linked else top):
        return _merge(path, branch, base)


def _merge(path: Path, branch: str, base: str) -> str:
    published = bool(base)
    base = _base(path, base)
    source = _source(path, base, published=published)
    if not source:
        raise wt.WorktreeError(f"There is no {base} branch to update from.")
    commit = wt._git(path, "rev-parse", f"{source}^{{commit}}").stdout.strip()
    # Last, right before the merge: a terminal or an agent can change any of these.
    if _branch(path) != branch:
        raise wt.WorktreeError(f"{branch} is no longer checked out here.")
    if _merge_head(path):
        raise wt.WorktreeError("A merge is already in progress here.")
    if wt.is_dirty(path):
        raise wt.WorktreeError("There are uncommitted changes. Commit them first.")
    if not wt._git(path, "merge-base", "--is-ancestor", commit, "HEAD", check=False).returncode:
        return f"Already up to date with {base}"
    behind = wt._git(path, "merge-base", "--is-ancestor", "HEAD", commit, check=False)
    if branch == base or not behind.returncode:
        _run(path, "merge", "--ff-only", source)
        return f"Updated from {base}"
    # Merged and committed in two steps, to know whose a failure is. Git refuses to start
    # over someone else's merge with a code above 1, and that one must not be undone. From
    # here on the merge is ours, also when a hook or a signature then stops the commit.
    result = wt._git(path, "merge", "--no-ff", "--no-commit", source, check=False)
    if result.returncode > 1 or _merge_head(path) != commit:
        raise wt.WorktreeError(_said(result))
    files = wt.conflicted_files(path)
    if not result.returncode:
        result = wt._git(path, "commit", "--no-edit", check=False)
    if result.returncode:
        wt._git(path, "merge", "--abort", check=False)
        raise Conflicts(base, files) if files else wt.WorktreeError(_said(result))
    return f"Updated from {base}"


def _run(path: Path, *args: str) -> None:
    result = wt._git(path, *args, check=False)
    if result.returncode:
        raise wt.WorktreeError(_said(result))


def _said(result: subprocess.CompletedProcess) -> str:
    return (result.stderr or result.stdout).strip() or "Git could not merge."


def _merge_head(path: Path) -> str:
    return wt._git(path, "rev-parse", "-q", "--verify", "MERGE_HEAD", check=False).stdout.strip()


class Conflicts(wt.WorktreeError):
    def __init__(self, base: str, files: list[str]) -> None:
        self.files = files
        super().__init__(f"Merging {base} conflicts, so it was undone.")


def main(args: list[str]) -> int:
    """`status|fetch PROJECT WORKSPACE [BASE]` or `merge PROJECT WORKSPACE BRANCH [BASE]`.

    Prints one line of JSON. `BASE` is an open pull request's. A failure says why in
    `error`, and `conflicts` names the files when that is the reason.
    """
    action, *rest = args or [""]
    needed = {"status": 2, "fetch": 2, "merge": 3}.get(action)
    if needed is None or len(rest) not in (needed, needed + 1):
        return 2
    project, workspace = map(Path, rest[:2])
    base = rest[needed] if len(rest) > needed else ""
    reply: dict[str, object] = {}
    try:
        if not is_folder_trusted(project):
            raise wt.WorktreeError("This project is not trusted.")
        if action == "status":
            reply = status(workspace, base)
        elif action == "fetch":
            fetch(workspace, base)
        else:
            reply["message"] = merge(workspace, rest[2], base)
    except Conflicts as exc:
        reply = {"error": str(exc), "conflicts": exc.files}
    except (OSError, ValueError, RuntimeError) as exc:
        reply = {"error": str(exc)}
    print(json.dumps(reply))
    return 1 if "error" in reply else 0
