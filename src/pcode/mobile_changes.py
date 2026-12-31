"""What the session a phone has open changed, for `pcode mobile`: the files, whether they
are merged, its pull requests, what CI says of what it pushed, and one file's diff at a time.

It answers as Pcode.app does (`RecordedChanges.swift`, `GitDiffProvider.swift`): Git's record
of the session's worktrees (`session_changes`), which outlives the merge and the worktree,
then the edits its tools made anywhere else. A file's diff is likewise each of the session's
commits to it in turn, then what is uncommitted: once merged, no comparison of two branches
shows it any more.
"""

from __future__ import annotations

import asyncio
import contextlib
import hashlib
import json
import logging
import os
import re
import subprocess
import sys
import threading
import time
from collections.abc import Awaitable, Callable, Iterable
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

from pcode import session_changes, session_commits, session_prs, worktree
from pcode.edits import edit_text
from pcode.git_diff import DIFF_ENV, DIFF_OPTIONS
from pcode.session_changes import _git, _landed
from pcode.sessions import SessionInfo

logger = logging.getLogger(__name__)

# What a phone gets of a session's files. The counts are of all of them.
MAX_FILES = 200
# What it gets of one file's diff. A minified line would make the whole of it as wide.
MAX_LINES = 1000
MAX_LINE = 400
MAX_PATCH = 128 * 1024
# What is read of Git's output for one.
MAX_READ = 4 * 1024 * 1024
GIT_SECONDS = 30.0
POLL_SECONDS = 2.0
# How often Git is asked again where changes stand, with nothing new from the session.
STANDING_SECONDS = 15.0
# How often GitHub is, as `BranchPRs.wait` in the app: an open pull request changes any minute.
PULL_SECONDS = {"OPEN": 30.0, "MERGED": 300.0, "CLOSED": 300.0}
NO_PULL_SECONDS = 60.0
ASK_SECONDS = 45.0
# And about CI on pushed work, as `CommitCIs.Entry.wait` in the app.
RUNNING_CI_SECONDS, FAILED_CI_SECONDS, SETTLED_CI_SECONDS = 20.0, 60.0, 600.0
# With no checks: soon after a push, when they take some seconds to appear, and later on.
AWAITED_CI_SECONDS, NO_CI_SECONDS = 15.0, 120.0
NOT_PUSHED_SECONDS = 300.0

# Furthest from merged first, as `MergeState.distanceFromMerged`.
UNCOMMITTED, UNMERGED, UNPUSHED, MERGED = "uncommitted", "unmerged", "unpushed", "merged"
_FURTHEST = (UNCOMMITTED, UNMERGED, UNPUSHED, MERGED)
_KINDS = {"created": "added", "copied": "added", "deleted": "deleted", "renamed": "renamed"}


@dataclass
class _File:
    """A changed file, and where its diff comes from."""

    path: str
    kind: str
    added: int = 0
    removed: int = 0
    # The worktrees it was changed in, each with every name it had there.
    trees: list[tuple[dict, list[str]]] = field(default_factory=list)
    patches: list[str] = field(default_factory=list)
    # Not all of an edit was kept.
    cut: bool = False

    def add(self, kind: str, added: int, removed: int) -> None:
        self.added += added
        self.removed += removed
        # Still new, however often it was edited since.
        if self.kind != "added" or kind == "deleted":
            self.kind = kind


def _place(tree: dict) -> Path:
    """Where a recorded worktree's files are now. What is left of one that is gone is in the
    main checkout."""
    root = Path(tree["root"])
    return root if not tree.get("gone") and root.is_dir() else Path(tree["main"])


def _is_there(tree: dict) -> bool:
    return _place(tree) == Path(tree["root"])


def _within(path: Path, folder: str) -> str | None:
    """`path` from `folder`, or None outside it."""
    return path.relative_to(folder).as_posix() if path.is_relative_to(folder) else None


class SessionChanges:
    """One session's changes, read again only where they may have moved on. Its methods
    block, and can be called from any thread."""

    def __init__(self, directory: Path, info: SessionInfo) -> None:
        self.directory = directory
        self.workspace = Path(info.workspace)
        self.project = Path(info.project or info.workspace)
        self._lock = threading.Lock()
        self._files: dict[str, _File] = {}
        # The edit events so far, and how much of the journal they were read from.
        self._edits: list[dict] = []
        self._read = 0
        self._signs: tuple | None = None
        self._looked = 0.0
        self._last: dict | None = None

    def look(self) -> dict:
        """The files and where they stand, as a phone gets them."""
        with self._lock:
            signs = _changed(self.directory / session_changes.FILE), self._read_edits()
            now = time.monotonic()
            if self._last is None or signs != self._signs or now - self._looked > STANDING_SECONDS:
                self._last = self._gather()
                self._signs, self._looked = signs, now
            return self._last

    def _read_edits(self) -> int:
        """Take in the edits journaled since last time; how many there are."""
        with contextlib.suppress(OSError), (self.directory / "transcript.jsonl").open("rb") as log:
            if os.fstat(log.fileno()).st_size < self._read:
                self._edits, self._read = [], 0
            log.seek(self._read)
            for line in log:
                if not line.endswith(b"\n"):
                    break  # Still being written.
                self._read += len(line)
                if b'"EditCompleted"' not in line:
                    continue
                with contextlib.suppress(ValueError):
                    record = json.loads(line)
                    if record.get("kind") == "EditCompleted" and record.get("path"):
                        self._edits.append(record)
        return len(self._edits)

    def _gather(self) -> dict:
        data = session_changes.load(self.directory) or {}
        trees = [data] if "root" in data else []
        trees = [tree for tree in trees + (data.get("worktrees") or []) if tree["files"]]
        files: dict[str, _File] = {}
        for tree in trees:
            place = _place(tree)
            for each in tree["files"]:
                counts = each["kind"], each["added"], each["removed"]
                file = files.setdefault(
                    str(place / each["path"]), _File(each["path"], each["kind"])
                )
                file.add(*counts)
                file.trees.append((tree, [each["path"], *each["names"]]))
        edited = self._edited(trees)
        for path, edits in edited.items():
            file = files[str(path)] = _File(self._shown(path), "")
            for edit in edits:
                kind = _KINDS.get(edit.get("operation", ""), "modified")
                file.kind = file.kind or kind
                file.add(kind, edit.get("added", 0), edit.get("removed", 0))
                file.patches.append(edit.get("patch") or "")
                file.cut |= bool(edit.get("truncated") or edit.get("omitted"))
        self._files = {hashlib.sha256(p.encode()).hexdigest()[:16]: f for p, f in files.items()}
        shared = [_shared(*each) for each in _by_checkout(self._own(edited)).items()]
        # A file Git doesn't track says nothing of the rest.
        state, base = _furthest([*map(_standing, trees), *filter(None, shared)])
        shown = list(self._files.items())[:MAX_FILES]
        return {
            "added": sum(file.added for file in files.values()),
            "removed": sum(file.removed for file in files.values()),
            "count": len(files),
            "state": state,
            "base": base,
            "files": [
                {
                    "id": identity,
                    "path": edit_text(file.path),
                    "kind": file.kind,
                    "added": file.added,
                    "removed": file.removed,
                }
                for identity, file in shown
            ],
        }

    def _edited(self, trees: list[dict]) -> dict[Path, list[dict]]:
        """The edits made outside the recorded worktrees: inside them Git's answer stands."""
        found: dict[Path, list[dict]] = {}
        roots = [os.path.realpath(tree["root"]) for tree in trees]
        # With its own worktree gone, a session's earlier edits resolve to the main checkout.
        moved = {
            os.path.join(os.path.realpath(tree["main"]), name)
            for tree in trees
            if "gone" not in tree and not _is_there(tree)
            for file in tree["files"]
            for name in (file["path"], *file["names"])
        }
        for edit in self._edits:
            if edit.get("operation") == "unchanged":
                continue
            path = Path(os.path.realpath(self.workspace / edit["path"]))
            if str(path) in moved or any(path.is_relative_to(root) for root in roots):
                continue
            found.setdefault(path, []).append(edit)
        return found

    def _own(self, paths: Iterable[Path]) -> list[Path]:
        """Those in the session's own folders. Git isn't run anywhere else: in a folder macOS
        guards, such as Documents, it hangs until someone answers a question on the Mac."""
        folders = {os.path.realpath(folder) for folder in (self.workspace, self.project)}
        folders -= {os.path.realpath(Path.home())}
        return [path for path in paths if any(path.is_relative_to(each) for each in folders)]

    def _shown(self, path: Path) -> str:
        for folder in (self.workspace, self.project):
            if (inside := _within(path, os.path.realpath(folder))) is not None:
                return inside
        inside = _within(path, str(Path.home()))
        return str(path) if inside is None else f"~/{inside}"

    def diff(self, identity: str) -> tuple[str, bool] | None:
        """A listed file's diff, and whether some was left out; None for any other."""
        with self._lock:
            file = self._files.get(identity)
        if file is None:
            return None
        parts, cut = list(file.patches), file.cut
        for tree, names in file.trees:
            for part, was_cut in _patches(tree, names):
                parts.append(part)
                cut |= was_cut
        return _shorten(parts, cut)


def _changed(path: Path) -> int:
    try:
        return path.stat().st_mtime_ns
    except OSError:
        return 0


# --- Where changes stand


def _furthest(standings: list[tuple[str, str] | None]) -> tuple[str, str]:
    """Of several, the one furthest from merged, with its branch."""
    known = [each for each in standings if each]
    if not known:
        return "", ""
    furthest = min(known, key=lambda each: _FURTHEST.index(each[0]))
    # The rest being merged says nothing of the one Git can't speak for.
    if len(known) < len(standings) and furthest[0] in (MERGED, UNPUSHED):
        return "", ""
    return furthest


def _merge_state(merged: bool, pushed: bool | None) -> str:
    if not merged:
        return UNMERGED
    return UNPUSHED if pushed is False else MERGED


def _standing(tree: dict) -> tuple[str, str] | None:
    """Where a recorded worktree's changes stand, None when there is no telling."""
    try:
        return _ask_standing(tree)
    except OSError, subprocess.SubprocessError, worktree.WorktreeError:
        return None


def _ask_standing(tree: dict) -> tuple[str, str] | None:
    """The record is from the session's last turn, and the user can have committed or merged
    since. Raises when Git fails, which says nothing either way."""
    base, main = tree["base"], Path(tree["main"])
    if _is_there(tree):
        root = Path(tree["root"])
        # Its own files: the record leaves out what else lies around there.
        names = [name for file in tree["files"] for name in (file["path"], *file["names"])]
        if _git(root, "status", "--porcelain", "--", *names):
            return UNCOMMITTED, base
        if base and not tree["commits"]:  # The user committed them, or took them back.
            return _merge_state(*_landed(main, root, "HEAD", base, ["HEAD"])), base
    elif tree["uncommitted"]:
        return None  # Some of it went with the worktree, whatever became of the rest.
    if not base or not tree["commits"]:
        return None
    merged, pushed = tree["merged"], tree["pushed"]
    if tree["unlanded"] and not (merged and pushed is not False):
        tip = tree["head"] or tree["unlanded"][-1]
        merged, pushed = _landed(main, main, tip, base, tree["unlanded"])
    return _merge_state(merged, pushed), base


def unfinished(record: dict, *, ask: bool = True) -> str:
    """Why the changes in a session's `changes.json` aren't finished, empty when they are merged
    or nothing is left to tell by. Goes by the record alone unless it may `ask` Git, and where
    Git fails. Pcode.app has the same (`GitDiffProvider.unfinished`)."""
    trees = [record] if "root" in record else []
    trees = [tree for tree in trees + (record.get("worktrees") or []) if tree.get("files")]
    known = []
    for tree in trees:
        if tree["merged"] and not tree["uncommitted"]:
            continue
        if not Path(tree["main"]).is_dir() or (tree["uncommitted"] and not _is_there(tree)):
            continue  # What there was to finish is gone.
        recorded = UNCOMMITTED if tree["uncommitted"] else UNMERGED
        try:
            known.append(_ask_standing(tree) if ask else (recorded, tree["base"]))
        except OSError, subprocess.SubprocessError, worktree.WorktreeError:
            known.append((recorded, tree["base"]))
    state, base = min(
        filter(None, known), key=lambda each: _FURTHEST.index(each[0]), default=("", "")
    )
    if state == UNCOMMITTED:
        return "Has uncommitted changes"
    return f"Not merged into {base}" if state == UNMERGED and base else ""


def _by_checkout(paths: list[Path]) -> dict[Path, list[str]]:
    """Edited files by the checkout they are in, leaving out those in none."""
    tops: dict[Path, Path | None] = {}
    found: dict[Path, list[str]] = {}
    for path in paths:
        folder = next(parent for parent in path.parents if parent.is_dir())
        if folder not in tops:
            top = b""
            with contextlib.suppress(OSError, subprocess.SubprocessError):
                top = _git(folder, "rev-parse", "--show-toplevel", check=False)
            tops[folder] = Path(os.fsdecode(top).rstrip("\n")) if top.strip() else None
        if (top := tops[folder]) is not None:
            found.setdefault(top, []).append(str(path))
    return found


def _shared(top: Path, paths: list[str]) -> tuple[str, str] | None:
    """Where files edited in a checkout with no record stand; None when Git tracks none."""
    try:
        base = _default_branch(top)
        if _git(top, "status", "--porcelain", "--", *paths):
            return UNCOMMITTED, base
        # The commit that last touched them: later ones there may be anyone's.
        last = _git(top, "log", "-1", "--format=%H", "--", *paths).decode().strip()
        if not last or not base:
            return None
        return _merge_state(*_landed(top, top, last, base, [last])), base
    except OSError, subprocess.SubprocessError, worktree.WorktreeError:
        return None


def _default_branch(top: Path) -> str:
    head = _git(top, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD", check=False)
    names = [head.decode().strip().removeprefix("origin/"), "main", "master"]
    for name in filter(None, names):
        if _git(top, "rev-parse", "--verify", "--quiet", f"refs/heads/{name}", check=False):
            return name
    return ""


# --- One file's diff


def _patches(tree: dict, names: list[str]):
    """What the session did to a file in one worktree, each with whether it was cut short."""
    place = _place(tree)
    options = (*DIFF_OPTIONS, "--patch")
    if commits := tree["commits"]:
        # In the order they were made, less any Git has since thrown away.
        walk = ("--ignore-missing", "--no-walk=unsorted", "--no-merges", "--format=")
        log = ("log", *walk, "--no-show-signature", *options, *commits)
        yield _read_some(place, *log, "--", *names)
    if _is_there(tree):
        yield _read_some(place, "diff", *options, "HEAD", "--", *names)
        if _git(place, "ls-files", "--others", "--exclude-standard", "--", names[0], check=False):
            yield _read_some(place, "diff", "--no-index", *options, "--", "/dev/null", names[0])


def _read_some(cwd: Path, *args: str) -> tuple[str, bool]:
    """The start of Git's output, and whether there was more. A generated file's diff can be
    any size, so the rest is never read. OSError when Git could not say."""
    process = subprocess.Popen(
        ["git", "-C", str(cwd), "-c", "core.quotePath=false", *args],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        env={**os.environ, **DIFF_ENV},
    )
    deadline = threading.Timer(GIT_SECONDS, process.kill)
    deadline.start()
    try:
        with process.stdout:
            data = process.stdout.read(MAX_READ + 1)
            if cut := len(data) > MAX_READ:
                process.kill()
        code = process.wait()
    finally:
        deadline.cancel()
        process.kill()
        process.wait()
    # With `--no-index`, 1 says that the files differ.
    if not cut and code and not (code == 1 and "--no-index" in args):
        raise OSError(f"git {args[0]} failed: {code}")
    return data[:MAX_READ].decode("utf-8", "replace"), cut


_HUNK = re.compile(r"@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@")
_SAID = ("Binary files ", "rename from ", "rename to ", "old mode ", "new mode ")


def _shorten(patches: list[str], cut: bool) -> tuple[str, bool]:
    """The patches' hunks as a phone shows them, and what Git says of a file with none."""
    lines: list[str] = []
    size = old = new = 0
    # Each on its own: one can end in the middle of a hunk.
    for line in (line for patch in patches for line in (None, *patch.split("\n"))):
        if line is None:
            old = new = 0
            continue
        line = line.removesuffix("\r")
        if old > 0 or new > 0:
            # By the hunk's own counts, so a removed `-- x` is not taken for a file's header.
            old -= line[:1] in ("-", " ", "")
            new -= line[:1] in ("+", " ", "")
            if line.startswith("\\"):
                continue
        elif header := _HUNK.match(line):
            old, new = (int(count or 1) for count in header.groups())
        elif line.startswith("Binary files "):
            line = "Binary file"
        elif not line.startswith(_SAID):
            continue
        line = edit_text(line)
        if len(line) > MAX_LINE:
            line = line[: MAX_LINE - 1] + "…"
        size += len(line.encode("utf-8", "replace")) + 1
        if len(lines) == MAX_LINES or size > MAX_PATCH:
            return "\n".join(lines), True
        lines.append(line)
    return "\n".join(lines), cut


# --- Pull requests


def created_pulls(directory: Path) -> list[dict]:
    """The pull requests pcode saw the session's commands create, newest first."""
    found: dict[str, dict] = {}
    try:
        lines = (directory / session_prs.FILE).read_text().splitlines()
    except OSError, ValueError:
        return []
    for line in lines:
        try:
            row = json.loads(line)
            repo, number, started = str(row["repo"]), int(row["number"]), float(row["startedAt"])
        except ValueError, KeyError, TypeError:
            continue
        if number <= 0 or not re.fullmatch(r"[A-Za-z0-9-]+/(?!\.\.?$)[A-Za-z0-9_.-]+", repo):
            continue
        key = f"{repo.lower()}#{number}"
        known = found.setdefault(
            key, {"repo": repo, "number": number, "started": started, "confirmed": False}
        )
        known["confirmed"] |= bool(row.get("confirmed"))
        known["started"] = min(known["started"], started)
    return sorted(found.values(), key=lambda pull: pull["started"], reverse=True)


class Pulls:
    """What GitHub last said of a session's pull requests: its branch's, and those it made.

    Asked as Pcode.app asks, by pcode itself in the session's trusted project with that
    project's environment, which picks the account.
    """

    def __init__(self, changes: SessionChanges) -> None:
        self._changes = changes
        self._asked_for: tuple | None = None
        self._due = 0.0
        self._branch: dict | None = None
        self._answers: dict[tuple[str, int], dict] = {}
        # Nobody can be asked: the project isn't trusted, or its environment doesn't load.
        self._cannot_ask = False

    def rows(self) -> list[dict]:
        """As a phone gets them. `own` speaks for the session's changes; the rest are links."""
        rows = [self._branch] if self._branch else []
        urls = {row["url"].lower() for row in rows}
        for pull in created_pulls(self._changes.directory):
            answer = self._answers.get((pull["repo"].lower(), pull["number"]))
            if answer is None:
                # Its command could also have named the branch's earlier one.
                if not pull["confirmed"] and not self._cannot_ask:
                    continue
            elif _timestamp(answer.get("createdAt")) < pull["started"] - 60:
                continue  # Older than the command, which only found it.
            row = _pull(pull["repo"], pull["number"], answer or {}, own=False)
            if row["url"].lower() not in urls:
                rows.append(row)
        return rows

    async def refresh(self) -> None:
        """Ask GitHub, if it is time to or something else is checked out now."""
        place, own = await asyncio.to_thread(self._checkout)
        created = await asyncio.to_thread(created_pulls, self._changes.directory)
        head = await asyncio.to_thread(_checked_out, place) if place else ""
        wanted = place, head, tuple((pull["repo"], pull["number"]) for pull in created)
        if wanted == self._asked_for and time.monotonic() < self._due:
            return
        if self._asked_for and wanted[:2] != self._asked_for[:2]:
            self._branch = None  # Merged, it said nothing of what is there now.
        project = self._changes.project
        env = await _environment(project)
        if env is not None:
            if head:
                self._ask_done(await _pcode(project, env, "--branch-pr", project, place), own)
            by_repo: dict[str, list[str]] = {}
            for repo, number in wanted[2]:
                by_repo.setdefault(repo, []).append(str(number))
            for repo, numbers in by_repo.items():
                answer = await _pcode(
                    project, env, "--session-pr-status", project, repo, *numbers[:50]
                )
                for row in answer or []:
                    self._answers[row["repo"].lower(), row["number"]] = row
        self._cannot_ask = env is None
        self._asked_for = wanted
        states = [row["state"] for row in self.rows()]
        wait = min((PULL_SECONDS.get(state, NO_PULL_SECONDS) for state in states), default=60.0)
        self._due = time.monotonic() + wait

    def _checkout(self) -> tuple[Path | None, bool]:
        """Where the session's branch is checked out, and whether the branch is its own: in a
        shared checkout a pull request is the branch's, not the session's work."""
        workspace = self._changes.workspace
        if not workspace.is_dir() or not self._changes.project.is_dir():
            return None, False
        try:
            return workspace, worktree.describe(workspace) is not None
        except OSError, worktree.WorktreeError:
            return None, False

    def _ask_done(self, answer: list[dict] | None, own: bool) -> None:
        if answer is None:
            return  # A failure keeps the last answer.
        found = next((row for row in answer if "number" in row), None)
        self._branch = None
        if found is None:
            return
        link = re.fullmatch(r"https://github\.com/([^/]+/[^/]+)/pull/\d+", found["url"])
        if link:
            self._branch = _pull(link[1], found["number"], found, own=own)


def _pull(repo: str, number: int, answer: dict, *, own: bool) -> dict:
    checks = str(answer.get("checks") or "").upper()
    return {
        "repo": repo,
        "number": number,
        "url": f"https://github.com/{repo}/pull/{number}",
        "title": answer.get("title") or "",
        "state": answer.get("state") or "",
        "draft": bool(answer.get("isDraft")),
        "checks": {
            "SUCCESS": "passed",
            "FAILURE": "failed",
            "ERROR": "failed",
            "PENDING": "pending",
            "EXPECTED": "pending",
        }.get(checks, ""),
        "own": own,
    }


def _timestamp(value: str | None) -> float:
    try:
        return datetime.fromisoformat(value or "").timestamp()
    except ValueError:
        return float("inf")


def _checked_out(place: Path) -> str:
    """The branch and commit there; empty for none."""
    try:
        return _git(place, "rev-parse", "--symbolic-full-name", "HEAD", check=False).decode() + (
            _git(place, "rev-parse", "HEAD", check=False).decode()
        )
    except OSError, subprocess.SubprocessError:
        return ""


class CommitChecks:
    """What CI says of the commit the session's work was pushed in (`commit_ci`), asked as
    Pcode.app asks (`CommitCIs`)."""

    def __init__(self, changes: SessionChanges) -> None:
        self._changes = changes
        self._asked_for: tuple | None = None
        self._since = self._due = 0.0
        # As `commit_ci` prints it. The app decides whether that is still news.
        self.said: dict | None = None

    async def refresh(self) -> None:
        """Ask GitHub, if it is time to or there is another commit."""
        work = await asyncio.to_thread(self._work)
        if work != self._asked_for:
            # What was said is of another commit.
            self._asked_for, self.said = work, None
            self._since, self._due = time.monotonic(), 0.0
        if not work or time.monotonic() < self._due:
            return
        project, answer = self._changes.project, None
        if (env := await _environment(project)) is not None:
            session = self._changes.directory.name
            answer = await _pcode(project, env, "--commit-ci", project, session)
        if answer is not None:  # A failure keeps the last answer.
            self.said = next((row for row in answer if "state" in row), None)
        self._due = time.monotonic() + self._wait(answer)

    def _wait(self, answer: list[dict] | None) -> float:
        if self.said:
            waits = {"running": RUNNING_CI_SECONDS, "failed": FAILED_CI_SECONDS}
            return waits.get(self.said["state"], SETTLED_CI_SECONDS)
        if answer == []:
            return NOT_PUSHED_SECONDS
        is_fresh = time.monotonic() - self._since < 180
        return AWAITED_CI_SECONDS if is_fresh else NO_CI_SECONDS

    def _work(self) -> tuple:
        """The session's commits as saved: another answer is due once this differs."""
        data = session_changes.load(self._changes.directory) or {}
        trees = [data] if "root" in data else []
        trees = [tree for tree in trees + (data.get("worktrees") or []) if tree.get("commits")]
        seen = [(t["commits"][-1], len(t["unlanded"]), t["pushed"]) for t in trees]
        # Added to by each commit and push in a shared checkout.
        made = _changed(self._changes.directory / session_commits.FILE)
        return (*seen, made) if seen or made else ()


async def _environment(project: Path) -> dict[str, str] | None:
    """The environment GitHub is asked with, or None when it must not be asked."""
    from pcode.remote import workspace_env
    from pcode.trust import is_folder_trusted

    # `direnv` runs the project's own code.
    if not project.is_dir() or not await asyncio.to_thread(is_folder_trusted, project):
        return None
    env, problem = await asyncio.to_thread(workspace_env, project)
    return None if problem else (env or dict(os.environ))


async def _pcode(project: Path, env: dict[str, str], *args: str | Path) -> list[dict] | None:
    """What a pcode command prints, a JSON object a line; None when it failed."""
    process = await asyncio.create_subprocess_exec(
        *(sys.executable, "-P", "-m", "pcode.cli", *map(str, args)),
        cwd=project,
        env=env,
        stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )
    try:
        output, _ = await asyncio.wait_for(process.communicate(), ASK_SECONDS)
    except TimeoutError:
        return None
    finally:
        if process.returncode is None:
            process.kill()
            await process.wait()
    if process.returncode:
        return None
    try:
        return [json.loads(line) for line in output.splitlines() if line.strip()]
    except ValueError:
        return None


async def follow(changes: SessionChanges, send: Callable[..., Awaitable[None]]) -> None:
    """Send what the session changed, then again whenever that moves on."""
    pulls, checks = Pulls(changes), CommitChecks(changes)

    async def ask(about: Pulls | CommitChecks) -> None:
        while True:
            try:
                await about.refresh()
            except Exception:
                logger.exception("Could not ask GitHub: %s", type(about).__name__)
                await asyncio.sleep(NO_PULL_SECONDS)
            await asyncio.sleep(POLL_SECONDS)

    asking = [asyncio.create_task(ask(about)) for about in (pulls, checks)]
    sent = None
    try:
        while True:
            looked = await asyncio.to_thread(changes.look)
            now = {**looked, "pulls": pulls.rows(), "ci": checks.said}
            if now != sent:
                await send(**now)
                sent = now
            await asyncio.sleep(POLL_SECONDS)
    finally:
        for task in asking:
            task.cancel()
        await asyncio.gather(*asking, return_exceptions=True)
