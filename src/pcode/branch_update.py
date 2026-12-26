"""Bring a checkout's branch up to date with its base, for Pcode.app's branch list.

The opposite direction of `/worktree merge`: the base's commits come into the branch, and
the base itself never moves. It merges rather than rebases, since the branch may be pushed
already, and a merge that conflicts is undone, so a checkout other sessions share is never
left halfway.
"""

import json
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


def update(path: Path, base: str = "") -> str:
    """Fetch the base and merge it in. Raises `WorktreeError`, leaving things as they were."""
    from pcode.task_worktrees import parent_operation

    linked = wt.describe(path)
    top = Path(wt._git(path, "rev-parse", "--show-toplevel").stdout.strip()).resolve()
    with parent_operation(top, linked.main if linked else top):
        return _update(path, base)


def _update(path: Path, base: str) -> str:
    branch = _branch(path)
    if not branch:
        raise wt.WorktreeError("No branch is checked out.")
    published = bool(base)
    base = base or base_branch(path)
    if not base:
        raise wt.WorktreeError(f"Could not tell which branch {branch} is based on.")
    if wt.is_dirty(path):
        raise wt.WorktreeError("There are uncommitted changes. Commit them first.")
    if _merging(path):
        raise wt.WorktreeError("A merge is already in progress here.")
    tracked = wt.tracking_ref(path, base)
    if tracked and not wt._fetch(path, tracked[0], base):
        # Merging what was fetched last would look like being up to date.
        raise wt.WorktreeError(f"Could not fetch {base} from {tracked[0]}.")
    source = _source(path, base, published=published)
    if not source:
        raise wt.WorktreeError(f"There is no {base} branch to update from.")
    before = wt._git(path, "rev-parse", "HEAD").stdout
    how = "--ff-only" if branch == base else "--no-edit"
    result = wt._git(path, "merge", how, source, check=False)
    if result.returncode:
        files = wt.conflicted_files(path)
        if _merging(path):
            wt._git(path, "merge", "--abort")
        if files:
            raise Conflicts(base, files)
        raise wt.WorktreeError((result.stderr or result.stdout).strip() or "Git could not merge.")
    if wt._git(path, "rev-parse", "HEAD").stdout == before:
        return f"Already up to date with {base}"
    return f"Updated from {base}"


def _merging(path: Path) -> bool:
    return not wt._git(path, "rev-parse", "-q", "--verify", "MERGE_HEAD", check=False).returncode


class Conflicts(wt.WorktreeError):
    def __init__(self, base: str, files: list[str]) -> None:
        self.files = files
        super().__init__(f"Merging {base} conflicts, so it was undone.")


def main(args: list[str]) -> int:
    """`status|update PROJECT WORKSPACE [BASE]`: one line of JSON.

    `BASE` is an open pull request's. An update that fails says why in `error`, and
    `conflicts` names the files when that is the reason.
    """
    if len(args) not in (3, 4) or args[0] not in ("status", "update"):
        return 2
    project, workspace = map(Path, args[1:3])
    base = args[3] if len(args) == 4 else ""
    reply: dict[str, object] = {}
    try:
        if not is_folder_trusted(project):
            raise wt.WorktreeError("This project is not trusted.")
        if args[0] == "status":
            reply = status(workspace, base)
        else:
            reply["message"] = update(workspace, base)
    except Conflicts as exc:
        reply = {"error": str(exc), "conflicts": exc.files}
    except (OSError, ValueError, RuntimeError) as exc:
        reply = {"error": str(exc)}
    print(json.dumps(reply))
    return 1 if "error" in reply else 0
