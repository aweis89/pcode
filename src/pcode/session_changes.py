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

Worktrees the session makes for itself (`own_worktrees`), often from a shared checkout,
each get a record of their own under `worktrees`. One that is `gone` is final.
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

from pcode import own_worktrees, worktree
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
    record_made(directory)


def record_made(directory: Path) -> None:
    """Save what changed in the worktrees the session made for itself, best effort."""
    with _writing:
        try:
            _record_made(directory)
        except Exception as error:  # noqa: BLE001 - as above.
            _log.debug("session worktrees not recorded: %s", error)


def record_made_in_background(directory: Path) -> threading.Thread:
    """Not a daemon, as below."""
    thread = threading.Thread(target=record_made, args=(directory,), name="session-worktrees")
    thread.start()
    return thread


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

        def signs():
            return _changed_at(log), own_worktrees.signs(directory)

        seen, recorded = await asyncio.to_thread(signs), time.monotonic()
        while True:
            await asyncio.sleep(HEAD_SECONDS)
            # Read before recording, so a commit made meanwhile counts as new.
            latest = await asyncio.to_thread(signs)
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
    saved = load(directory) or {}
    others = saved.pop("worktrees", None)
    saved = saved if "root" in saved else {}
    if any(not t["gone"] and t["root"] == str(linked.path) for t in others or []):
        return  # The session moved into a worktree it made.
    new = _look(linked, info.created, saved, removing)
    if new is None or new == saved:
        return
    _write(directory / FILE, {**new, "worktrees": others} if others else new)


def _look(linked: worktree.Worktree, since: str, old: dict, removing: bool = False) -> dict | None:
    """The record of a worktree that is there, or None while there is nothing to go by."""
    top = linked.path
    if _git(top, "rev-parse", "-q", "--verify", "MERGE_HEAD", check=False):
        return None  # Everything being merged in would count as this session's edits.
    missing = _git(top, "ls-files", "--deleted", "-z")
    pending = _stat(top, "diff", "HEAD") + _untracked(top)
    log = _head_log(top)
    made = _made_here(log.read_text("utf-8", "replace") if log and log.is_file() else "", since)
    base = _base_branch(linked, old)
    new = _summary(linked, top, "HEAD", base, made, old, pending)
    if not new["files"] and not old:
        return None
    return None if _being_removed(linked, missing, removing) else new


def _summary(
    linked: worktree.Worktree,
    at: Path,
    tip: str,
    base: str,
    made: list[str],
    old: dict,
    pending: list[dict],
) -> dict:
    """What the session's commits and `pending` come to, asked in the checkout `at`.

    `tip` is what the worktree has, or last had, checked out.
    """
    landed = set(old.get("landed") or [])
    commits = _own_commits(at, tip, [*(old.get("commits") or []), *made], landed)
    files: dict[str, dict] = {}
    if commits:
        # Given in the order they were made, so a file's last status is its current one.
        args = ("log", "--no-walk=unsorted", "--no-merges", "--format=", "--no-show-signature")
        _add(files, _stat(at, *args, *commits))
    _add(files, pending)
    # Made and deleted again: nothing came of it.
    shown = [f for f in files.values() if not (f["first"] == "A" and f["kind"] == "deleted")]
    unlanded = [c for c in commits if c not in landed]
    merged, pushed = False, None
    if commits and base:
        merged, pushed = _landed(linked.main, at, tip, base, unlanded)
    if merged and pushed is not False:
        landed, unlanded = set(commits), []
    head = _git(at, "rev-parse", tip).decode().strip()
    return {
        "version": 1,
        "root": str(linked.path),
        "main": str(linked.main),
        "branch": linked.branch,
        "base": base,
        # Speaks for the session's commits only while it has them all.
        "head": head if _has(at, tip, unlanded) else "",
        "uncommitted": bool(pending),
        # A file rewritten with as many lines makes a new record too, so the app reads its patch.
        "edited": max((_changed_at(at / f["path"]) for f in pending), default=0),
        "merged": merged,
        "pushed": pushed,
        "commits": commits,
        "landed": [c for c in commits if c in landed],
        "unlanded": unlanded,
        "files": [{k: f[k] for k in ("path", "names", "kind", "added", "removed")} for f in shown],
    }


def _record_made(directory: Path) -> None:
    info = read_info(directory)
    data = load(directory) or {"version": 1}
    before = data.get("worktrees") or []
    trees = list(before)
    known = {_registered(tree) for tree in trees}
    for each, linked in own_worktrees.found(directory, info.id):
        if each not in known:
            base = _base_branch(linked, {})
            start_head = _start_head(each, linked.path)
            base_head = (
                _git(linked.main, "rev-parse", "--verify", f"refs/heads/{base}", check=False)
                .decode()
                .strip()
                if base
                else ""
            )
            carried_commits, carried_landed, carried_base, trees = _carry_reopened(
                trees, linked, start_head
            )
            empty = {
                "version": 1,
                "root": str(linked.path),
                "main": str(linked.main),
                "branch": linked.branch,
                "base": carried_base or base,
                "head": "",
                "uncommitted": False,
                "merged": False,
                "pushed": None,
                "commits": carried_commits,
                "landed": carried_landed,
                "unlanded": [c for c in carried_commits if c not in set(carried_landed)],
                "files": [],
            }
            own_worktrees.hold(directory, each)
            trees.append(
                empty
                | {
                    "admin": str(each.admin),
                    "made": each.made,
                    "gone": False,
                    "start_head": start_head,
                    "base_head": base_head,
                }
            )
    trees = [tree if tree["gone"] else _made(directory, tree, info.created) for tree in trees]
    if trees != before:
        _write(directory / FILE, data | {"worktrees": trees})


def _base_branch(linked: worktree.Worktree, old: dict) -> str:
    """The branch `linked` is meant for, kept stable once known; empty if indeterminate."""
    if recorded := worktree.recorded_base(linked):
        return recorded
    if saved := old.get("base"):
        return saved
    try:
        branch = worktree.mainline_branch(linked.main)
    except worktree.WorktreeError:
        return ""
    return "" if branch == linked.branch else branch


def _start_head(each: own_worktrees.Registered, path: Path) -> str:
    """The commit `each` was created on, read from its initial reflog entry if available."""
    with suppress(OSError):
        first = each.log.read_text("utf-8", "replace").split("\n", 1)[0]
        fields = first.partition("\t")[0].split()
        if len(fields) >= 2 and _OID.fullmatch(fields[1]):
            return fields[1]
    return _git(path, "rev-parse", "--verify", "HEAD", check=False).decode().strip()


def _ancestors_of(top: Path, ref: str, commits: list[str]) -> bool:
    if not ref or not commits:
        return False
    try:
        return not _git(top, "rev-list", "--max-count=1", *commits, "--not", ref)
    except OSError, subprocess.SubprocessError:
        return False


def _carry_reopened(
    trees: list[dict], linked: worktree.Worktree, start_head: str
) -> tuple[list[str], list[str], str, list[dict]]:
    """Adopt earlier unlanded gone records when a new worktree reopens that same branch."""
    if not start_head or linked.branch in ("", worktree.DETACHED):
        return [], [], "", trees
    commits: list[str] = []
    landed: list[str] = []
    base = ""
    kept: list[dict] = []
    for tree in trees:
        if (
            tree["gone"]
            and tree["main"] == str(linked.main)
            and tree["branch"] == linked.branch
            and tree["unlanded"]
            and _ancestors_of(linked.main, start_head, tree["unlanded"])
        ):
            commits += tree.get("commits") or []
            landed += tree.get("landed") or []
            base = base or tree.get("base") or ""
        else:
            kept.append(tree)
    return commits, landed, base, kept


def _registered(tree: dict) -> own_worktrees.Registered:
    return own_worktrees.Registered(Path(tree["admin"]), tree["made"])


def _made(directory: Path, old: dict, since: str) -> dict:
    """The latest record of a worktree the session made; `old` when there is no telling."""
    each = _registered(old)
    kept = {k: old[k] for k in ("admin", "made", "start_head", "base_head") if k in old}
    try:
        if path := each.path():
            own_worktrees.hold(directory, each)
            linked = worktree.describe(path)
            if linked is None or linked.path != path.resolve():
                return old
            new = _look(linked, since, old)
            # Half removed, Git may have answered for something else.
            return {**new, **kept, "gone": False} if new and each.path() else old
        return {**_last_look(each, old, since), **kept, "gone": True}
    except OSError, ValueError, subprocess.SubprocessError, worktree.WorktreeError:
        return old


def _last_look(each: own_worktrees.Registered, old: dict, since: str) -> dict:
    """What a worktree that is gone left behind: its commits. The rest went with it."""
    linked = worktree.Worktree(Path(old["root"]), old["branch"], Path(old["main"]))
    base = _base_branch(linked, old)
    log = own_worktrees.read(each)
    if log is not None:
        made, tip = _made_here(log, since), _tip(log)
    elif base:
        made, tip = _merged_since(
            linked,
            base,
            each.made // 10**9,
            old.get("start_head") or "",
            old.get("base_head") or "",
        )
    else:
        made, tip = [], ""
    new = _summary(linked, linked.main, tip or old["head"] or base or "HEAD", base, made, old, [])
    own_worktrees.release(each)
    return new


def _merged_since(
    linked: worktree.Worktree, base: str, start: int, start_head: str = "", base_head: str = ""
) -> tuple[list[str], str]:
    """Commits merged by name into `base`, for a worktree that went while nobody looked."""
    path = _git(
        linked.main, "rev-parse", "--path-format=absolute", "--git-path", f"logs/refs/heads/{base}"
    )
    commits, tip = [], ""
    log = Path(os.fsdecode(path).rstrip("\n"))
    known_exclude = [
        ref
        for ref in dict.fromkeys((start_head, base_head))
        if ref
        and _OID.fullmatch(ref)
        and _git(linked.main, "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}", check=False)
    ]
    for old, new, when, action in _entries(
        log.read_text("utf-8", "replace") if log.is_file() else ""
    ):
        if when < start or not action.startswith(f"merge {linked.branch}:"):
            continue
        if not _OID.fullmatch(old) or not _OID.fullmatch(new) or set(old) == {"0"}:
            continue
        if _ancestors_of(linked.main, base_head or start_head, [new]):
            continue
        parents = _git(linked.main, "rev-list", "--parents", "-1", new).decode().split()[1:]
        walk = parents[1] if len(parents) >= 2 and parents[0] == old else new
        listed = _git(
            linked.main,
            "rev-list",
            "--first-parent",
            "--reverse",
            "--no-merges",
            walk,
            "--not",
            old,
            *known_exclude,
        )
        commits += listed.decode().split()
        tip = new
    return commits, tip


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


def _entries(log: str) -> list[tuple[str, str, int, str]]:
    """What each line of a reflog moved from and to, when, and why."""
    entries = []
    for line in log.split("\n"):
        line = line.rstrip("\r")
        if "\t" not in line:
            continue
        meta, _, action = line.partition("\t")
        fields = meta.split()
        if len(fields) < 4:
            continue
        try:
            # `old new Name <email> seconds zone`; Git's time has whole seconds only.
            when = int(fields[-2])
        except ValueError:
            continue
        entries.append((fields[0], fields[1], when, action))
    return entries


def _made_here(log: str, since: str) -> list[str]:
    """Commits made in the worktree of this HEAD log since the session began, oldest first."""
    start = int(datetime.fromisoformat(since).timestamp())
    return [
        new for _, new, when, action in _entries(log) if _CREATES.match(action) and when >= start
    ]


def _tip(log: str) -> str:
    entries = _entries(log)
    return entries[-1][1] if entries else ""


def _own_commits(at: Path, tip: str, candidates: list[str], landed: set[str]) -> list[str]:
    """The `candidates` that still count.

    One that neither `tip` nor a branch here holds any more was amended, rebased or thrown
    away, and is left out, unless it had `landed`: a squash merge leaves the commits
    themselves behind. Some can come from a worktree that is gone.
    """
    candidates = list(dict.fromkeys(c for c in candidates if _OID.fullmatch(c)))
    if not candidates:
        return []
    listed = _git(
        at, "cat-file", "--batch-check", input="".join(f"{c}\n" for c in candidates).encode()
    )
    present = [line.split()[0] for line in listed.decode().splitlines() if " commit " in line]
    if not present:
        return []
    # Not remote branches: one still has a pushed commit after it was amended here.
    lost = set(_git(at, "rev-list", *present, "--not", tip, "--branches").decode().split())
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


def _landed(
    main: Path, at: Path, tip: str, base: str, unlanded: list[str]
) -> tuple[bool, bool | None]:
    """Whether the branch the work goes to has it, and whether that one's remote does.

    The remote answer is None without a remote copy of that branch. Asked of the commits
    rather than of `tip`, which can be on another branch than some of them.
    """
    tracked = worktree.tracking_ref(main, base)

    def holds(ref: str) -> bool:
        if _has(at, ref, unlanded):
            return True
        return _has(at, tip, unlanded) and worktree._squashed_into(at, ref, tip)

    pushed = holds(tracked[1]) if tracked else None
    return bool(pushed) or holds(f"refs/heads/{base}"), pushed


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
