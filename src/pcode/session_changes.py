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
import subprocess
import tempfile
import threading
import time
from contextlib import asynccontextmanager, suppress
from datetime import datetime
from pathlib import Path

from pcode import worktree
from pcode.edits import source_lines
from pcode.git_diff import DIFF_ENV, DIFF_OPTIONS
from pcode.sessions import read_info, session_root

FILE = "changes.json"
REFRESH_SECONDS = 20.0
# A commit made during a turn is saved this soon.
HEAD_SECONDS = 2.0
GIT_SECONDS = 30.0
# Removing a worktree waits this long for its last record.
REMOVAL_SECONDS = 5.0
MAX_COMMITS = 500
MAX_UNTRACKED = 1000
MAX_UNTRACKED_BYTES = 1024 * 1024

# HEAD log actions that create a commit here. A merge, pull or reset only moves to one.
_CREATES = re.compile(
    r"(commit|cherry-pick|revert|am)\b|[^:]*\((pick|reword|edit|squash|fixup|continue)\)"
)
_OID = re.compile(r"[0-9a-f]{40}(?:[0-9a-f]{24})?")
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


def record(directory: Path, workspace: Path, *, removing: bool = False) -> None:
    """Save what the session kept in `directory` has changed in `workspace`, best effort.

    `removing` is for the caller about to remove that worktree.
    """
    with _writing:
        try:
            _record(directory, workspace, removing)
        except Exception as error:  # noqa: BLE001 - a turn or a removal must not fail over this.
            _log.debug("session changes not recorded: %s", error)


def record_in_background(directory: Path, workspace: Path) -> threading.Thread:
    """Not a daemon: a one-shot run exits right after its turn, and this still has to land."""
    thread = threading.Thread(target=record, args=(directory, workspace), name="session-changes")
    thread.start()
    return thread


def record_owners(linked: worktree.Worktree) -> None:
    """Save the changes of each session that owns `linked`, which is about to be removed."""

    def run():
        for directory in directories:
            record(directory, linked.path, removing=True)

    named = [owner for owner in worktree.owners_of(linked) if re.fullmatch(r"[\w-]+", owner)]
    directories = [path for owner in named if (path := session_root() / owner).is_dir()]
    if directories:
        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        thread.join(REMOVAL_SECONDS)


@asynccontextmanager
async def following(directory: Path | None, workspace: Path):
    """Keep the record current during a turn, and once more when it ends in any way.

    Nothing is awaited at the end: a cancel arriving there would turn a finished turn
    into a cancelled one.
    """
    if directory is None:
        yield
        return

    async def refresh():
        log = await asyncio.to_thread(_head_log, workspace)
        seen, recorded = _changed_at(log), time.monotonic()
        while True:
            await asyncio.sleep(HEAD_SECONDS)
            # Read before recording, so a commit made meanwhile counts as new.
            latest = _changed_at(log)
            if latest == seen and time.monotonic() - recorded < REFRESH_SECONDS:
                continue
            await asyncio.to_thread(record, directory, workspace)
            seen, recorded = latest, time.monotonic()

    task = asyncio.create_task(refresh())
    try:
        yield
    finally:
        task.cancel()
        record_in_background(directory, workspace)


def _head_log(top: Path) -> Path | None:
    """Git's log of what `top` had checked out, which each commit there adds to."""
    try:
        path = _git(top, "rev-parse", "--path-format=absolute", "--git-path", "logs/HEAD")
    except OSError, subprocess.SubprocessError:
        return None
    return Path(os.fsdecode(path).rstrip("\n"))


def _changed_at(path: Path | None) -> int:
    try:
        return path.stat().st_mtime_ns if path else 0
    except OSError:
        return 0


def _git(cwd: Path, *args: str, input: bytes | None = None, check: bool = True) -> bytes:
    """Git's output. Bounded, and it neither takes the index lock nor writes objects."""
    result = subprocess.run(
        ["git", "-C", str(cwd), "-c", "core.quotePath=false", *args],
        capture_output=True,
        env={**os.environ, **DIFF_ENV},
        input=input,
        timeout=GIT_SECONDS,
        check=False,
    )
    if check and result.returncode:
        raise OSError(f"git {args[0]} failed: {result.stderr.decode('utf-8', 'replace').strip()}")
    return result.stdout if result.returncode == 0 else b""


def _record(directory: Path, workspace: Path, removing: bool) -> None:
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
    landed = set(old.get("landed") or [])
    commits = _own_commits(top, info.created, old.get("commits") or [], landed)
    files: dict[str, dict] = {}
    if commits:
        # Given in the order they were made, so a file's last status is its current one.
        args = ("log", "--no-walk=unsorted", "--no-merges", "--format=", "--no-show-signature")
        _add(files, _stat(top, *args, *commits))
    missing = _git(top, "ls-files", "--deleted", "-z")
    pending = _stat(top, "diff", "HEAD") + _untracked(top)
    _add(files, pending)
    # Made and deleted again: nothing came of it.
    shown = [f for f in files.values() if not (f["first"] == "A" and f["kind"] == "deleted")]
    if not shown and not old:
        return
    unlanded = [c for c in commits if c not in landed]
    base, merged, pushed = _landed(linked, unlanded) if commits else ("", False, None)
    if merged and pushed is not False:
        landed, unlanded = set(commits), []
    head = _git(top, "rev-parse", "HEAD").decode().strip()
    new = {
        "version": 1,
        "root": str(top),
        "main": str(linked.main),
        "branch": linked.branch,
        "base": base,
        # Speaks for the session's commits only while it has them all.
        "head": head if _has(top, "HEAD", unlanded) else "",
        "uncommitted": bool(pending),
        "merged": merged,
        "pushed": pushed,
        "commits": commits,
        "landed": [c for c in commits if c in landed],
        "unlanded": unlanded,
        "files": [{k: f[k] for k in ("path", "names", "kind", "added", "removed")} for f in shown],
    }
    if new == old or _being_removed(linked, missing, removing):
        return
    _write(directory / FILE, new)


def _being_removed(linked: worktree.Worktree, missing: bytes, removing: bool) -> bool:
    """Whether the files found missing are a removal under way, not the session's work."""
    if not removing:
        marker = worktree._removing_marker(linked)
        if marker is None or marker.exists():
            return True
        if missing:
            time.sleep(0.5)  # A plain `git worktree remove` leaves no mark but its progress.
    return _git(linked.path, "ls-files", "--deleted", "-z") != missing


def _untracked(top: Path) -> list[dict]:
    """New files not yet added. One that isn't text is a tool's output (a profile, a cache)."""
    listed = _git(top, "ls-files", "--others", "--exclude-standard", "-z")
    entries = []
    for raw in listed.split(b"\0")[:MAX_UNTRACKED]:
        path = top / os.fsdecode(raw)
        # A nested repository is listed as a directory.
        if not raw or raw.endswith(b"/") or path.is_symlink() or not path.is_file():
            continue
        if path.stat().st_size > MAX_UNTRACKED_BYTES or b"\0" in (data := path.read_bytes()):
            continue
        added = len(source_lines(data.decode("utf-8", "replace")))
        name = raw.decode("utf-8", "replace")
        entries.append({"path": name, "old": "", "status": "A", "added": added, "removed": 0})
    return entries


def _own_commits(top: Path, since: str, known: list[str], landed: set[str]) -> list[str]:
    """Commits made in this worktree since the session began, oldest first, plus `known`.

    `known` ones can come from a worktree that is gone. One that no branch here holds any
    more was amended, rebased or thrown away, and is left out, unless it had `landed`: a
    squash merge leaves the commits themselves behind.
    """
    start = datetime.fromisoformat(since).timestamp()
    log = _head_log(top)
    made = []
    for line in log.read_text("utf-8", "replace").splitlines() if log and log.is_file() else ():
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
    # Not remote branches: one still has a pushed commit after it was amended here.
    lost = set(_git(top, "rev-list", *present, "--not", "HEAD", "--branches").decode().split())
    return [c for c in present if c not in lost or c in landed][-MAX_COMMITS:]


def _stat(top: Path, command: str, *args: str) -> list[dict]:
    """Per-file status and line counts from a `git log` or `git diff`."""
    raw = _git(top, command, *DIFF_OPTIONS, "--raw", "--numstat", "-z", *args, "--")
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
        file = file or files.get(path) or {"first": status, "names": [], "added": 0, "removed": 0}
        file["path"] = path
        if status == "R":  # The app's edit events still have the earlier name.
            file["names"].append(entry["old"])
        file["added"] += entry["added"]
        file["removed"] += entry["removed"]
        kind = _KINDS.get(status, "modified")
        # Still new, however often it was edited since.
        file["kind"] = "added" if file["first"] == "A" and kind != "deleted" else kind
        files[path] = file


def _has(top: Path, ref: str, commits: list[str]) -> bool:
    return not commits or not _git(top, "rev-list", "--max-count=1", *commits, "--not", ref)


def _landed(linked: worktree.Worktree, unlanded: list[str]) -> tuple[str, bool, bool | None]:
    """The branch the work goes to, whether that has it, and whether its remote does.

    The remote answer is None without a remote copy of that branch. Asked of the commits
    rather than of `HEAD`, which can be on another branch than some of them.
    """
    top = linked.path
    base = worktree.recorded_base(linked) or worktree.mainline_branch(linked.main)
    tracked = worktree.tracking_ref(linked.main, base)

    def holds(ref: str) -> bool:
        if _has(top, ref, unlanded):
            return True
        return _has(top, "HEAD", unlanded) and worktree._squashed_into(top, ref)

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
