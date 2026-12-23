"""What a session changed in its own worktree, read from Git and kept with the session.

Edit-tool events miss files changed by shell commands, and Git alone has no answer once
the work is merged (nothing differs from mainline any more) or the worktree is deleted.
So the session's commits and uncommitted files are saved to `changes.json` in its
directory while they can still be read: during a turn, however the turn ends, when the
session is reopened, and before its worktree is removed. Pcode.app shows it in the title.

A worktree has its own HEAD log, which names the commits made in it. That stays right
after merges in either direction, where comparing with a branch or a starting commit
would lose the session's work or claim other people's. A shared checkout has no such log,
so it gets no record and the app keeps to the edit tools' events.
"""

import asyncio
import json
import logging
import os
import re
import tempfile
import threading
from contextlib import asynccontextmanager, suppress
from datetime import datetime
from pathlib import Path

from pcode import worktree
from pcode.git_diff import DIFF_ENV, DIFF_OPTIONS, GitDiffError, _git, _snapshot
from pcode.sessions import SessionError, read_info, session_root

FILE = "changes.json"
REFRESH_SECONDS = 20.0
# A turn waits this long for its last record; a slower one still lands by itself.
SETTLE_SECONDS = 5.0
MAX_COMMITS = 500

# HEAD log actions that create a commit here. A merge, pull or reset only moves to one.
_CREATES = re.compile(
    r"(commit|cherry-pick|revert|am)\b|[^:]*\((pick|reword|edit|squash|fixup|continue)\)"
)
_OID = re.compile(r"[0-9a-f]{40}(?:[0-9a-f]{24})?")
_ERRORS = (GitDiffError, SessionError, worktree.WorktreeError, OSError, ValueError)
_log = logging.getLogger(__name__)
# One at a time, so a slow earlier look can't replace a later one.
_writing = threading.Lock()


def load(directory: Path) -> dict | None:
    """The record kept in a session's directory; None when there is none to read."""
    try:
        data = json.loads((directory / FILE).read_text())
    except OSError, ValueError:
        return None
    return data if isinstance(data, dict) and data.get("version") == 1 else None


def record(directory: Path, workspace: Path) -> None:
    """Save what the session kept in `directory` has changed in `workspace`, best effort."""
    with _writing:
        try:
            _record(directory, workspace)
        except _ERRORS as error:
            _log.debug("session changes not recorded: %s", error)


def record_in_background(directory: Path, workspace: Path) -> None:
    threading.Thread(target=record, args=(directory, workspace), daemon=True).start()


def record_owners(linked: worktree.Worktree) -> None:
    """Save the changes of each session that owns `linked`, which is about to be removed."""
    for owner in worktree.owners_of(linked):
        directory = session_root() / owner
        if re.fullmatch(r"[\w-]+", owner) and directory.is_dir():
            record(directory, linked.path)


@asynccontextmanager
async def following(directory: Path | None, workspace: Path):
    """Keep the record current during a turn, and right once it ends in any way."""
    if directory is None:
        yield
        return

    async def refresh():
        while True:
            await asyncio.sleep(REFRESH_SECONDS)
            await asyncio.to_thread(record, directory, workspace)

    task = asyncio.create_task(refresh())
    try:
        yield
    finally:
        task.cancel()
        with suppress(TimeoutError):
            await asyncio.wait_for(
                asyncio.to_thread(record, directory, workspace), timeout=SETTLE_SECONDS
            )


def _record(directory: Path, workspace: Path) -> None:
    linked = worktree.describe(workspace)
    if linked is None:
        return
    info = read_info(directory)
    owners = worktree.owners_of(linked)
    if owners and info.id not in owners:
        return
    top = linked.path
    if _git(top, "rev-parse", "-q", "--verify", "MERGE_HEAD", check=False):
        return  # Everything being merged in would count as this session's edits.
    old = load(directory) or {}
    commits = _own_commits(top, info.created, old.get("commits") or [])
    files: dict[str, dict] = {}
    if commits:
        # Given in the order they were made, so a file's last status is its current one.
        args = ("log", "--no-walk=unsorted", "--no-merges", "--format=", "--no-show-signature")
        _add(files, _stat(top, *args, *commits))
    pending = [
        entry
        for entry in _stat(top, "diff", "HEAD", _snapshot(top))
        # A new binary nobody committed is a tool's output (a profile, a cache).
        if not (entry["status"] == "A" and entry["binary"])
    ]
    _add(files, pending)
    # Made and deleted again: nothing came of it.
    shown = [f for f in files.values() if not (f["first"] == "A" and f["kind"] == "deleted")]
    if not shown and not old:
        return
    base, merged, pushed = _landed(linked)
    new = {
        "version": 1,
        "root": str(top),
        "main": str(linked.main),
        "branch": linked.branch,
        "base": base,
        "head": _git(top, "rev-parse", "HEAD").decode().strip(),
        "uncommitted": bool(pending),
        "merged": merged,
        "pushed": pushed,
        "commits": commits,
        "files": [{k: f[k] for k in ("path", "kind", "added", "removed")} for f in shown],
    }
    if new != old:
        _write(directory / FILE, new)


def _own_commits(top: Path, since: str, known: list[str]) -> list[str]:
    """Commits made in this worktree since the session began, oldest first, plus `known`.

    `known` ones can come from a worktree that is gone. One from this worktree that no
    branch holds any more was amended, rebased or thrown away, and is left out.
    """
    start = datetime.fromisoformat(since).timestamp()
    log = Path(
        _git(top, "rev-parse", "--path-format=absolute", "--git-path", "logs/HEAD").decode().strip()
    )
    made = []
    for line in log.read_text("utf-8", "replace").splitlines() if log.is_file() else ():
        meta, _, action = line.partition("\t")
        fields = meta.split()
        # `old new Name <email> seconds zone`; Git's time has whole seconds only.
        if _CREATES.match(action) and int(fields[-2]) >= int(start):
            made.append(fields[1])
    candidates = list(dict.fromkeys(c for c in [*known, *made] if _OID.fullmatch(c)))
    if not candidates:
        return []
    listed = _git(
        top, "cat-file", "--batch-check", input="".join(f"{c}\n" for c in candidates).encode()
    )
    present = [line.split()[0] for line in listed.decode().splitlines() if " commit " in line]
    if not present:
        return []
    lost = set(_git(top, "rev-list", *present, "--not", "HEAD", "--all").decode().split())
    return [c for c in present if c not in lost or c not in made][-MAX_COMMITS:]


def _stat(top: Path, command: str, *args: str) -> list[dict]:
    """Per-file status and line counts from a `git log` or `git diff`."""
    raw = _git(
        top, command, *DIFF_OPTIONS, "--raw", "--numstat", "-z", *args, "--",
        env={**os.environ, **DIFF_ENV},
    )  # fmt: skip
    fields = iter(raw.decode("utf-8", "replace").split("\0"))
    statuses: dict[str, str] = {}
    entries = []
    for field in fields:
        field = field.lstrip("\n")
        if field.startswith(":"):
            status = field.rsplit(" ", 1)[1][0]
            path = next(fields)
            if status in "RC":
                path = next(fields)
            statuses[path] = status
        elif field.count("\t") >= 2:
            added, removed, path = field.split("\t", 2)
            old = ""
            if not path:  # A rename or copy names both sides in fields of their own.
                old, path = next(fields), next(fields)
            entries.append(
                {
                    "path": path,
                    "old": old,
                    "status": statuses.get(path, "M"),
                    "binary": added == "-",
                    "added": 0 if added == "-" else int(added),
                    "removed": 0 if removed == "-" else int(removed),
                }
            )
    return entries


_KINDS = {"A": "added", "C": "added", "D": "deleted", "R": "renamed"}


def _add(files: dict[str, dict], entries: list[dict]) -> None:
    """Add `entries` to each file's totals, as the app does for edits to one file."""
    for entry in entries:
        path, status = entry["path"], entry["status"]
        file = files.pop(entry["old"], None) if status == "R" else None
        file = file or files.get(path) or {"first": status, "added": 0, "removed": 0}
        file["path"] = path
        file["added"] += entry["added"]
        file["removed"] += entry["removed"]
        kind = _KINDS.get(status, "modified")
        # Still new, however often it was edited since.
        file["kind"] = "added" if file["first"] == "A" and kind != "deleted" else kind
        files[path] = file


def _landed(linked: worktree.Worktree) -> tuple[str, bool, bool | None]:
    """The branch the work goes to, whether that has it, and whether its remote does.

    The remote answer is None without a remote copy of that branch.
    """
    base = worktree.recorded_base(linked) or worktree.mainline_branch(linked.main)
    tracked = worktree.tracking_ref(linked.main, base)

    def holds(ref: str) -> bool:
        ahead = worktree._commits_past(linked.path, "HEAD", [ref])
        return ahead == 0 or worktree._squashed_into(linked.path, ref)

    pushed = holds(tracked[1]) if tracked else None
    return base, bool(pushed) or holds(f"refs/heads/{base}"), pushed


def _write(path: Path, data: dict) -> None:
    fd, name = tempfile.mkstemp(prefix=".changes.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(data, stream)
        os.replace(name, path)
    except BaseException:
        with suppress(OSError):
            os.unlink(name)
        raise
