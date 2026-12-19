"""Per-turn Git receipts. Evidence for verification, never authority to deliver.

No subprocesses or Git config evaluation in discovered checkouts. Only ordinary
main checkouts and bidirectionally registered linked worktrees are recognized.
Shell capture is deliberately narrow: arbitrary scripts and jobs adopted after a
restart still need transcript evidence. Never attribute a shared HEAD delta.
"""

from __future__ import annotations

import os
import re
import shlex
import stat
from collections.abc import Collection, Mapping
from contextlib import contextmanager, suppress
from contextvars import ContextVar
from dataclasses import dataclass, replace
from pathlib import Path
from typing import TYPE_CHECKING, Literal
from uuid import uuid4

from pydantic import TypeAdapter

if TYPE_CHECKING:
    from pcode.sessions import SavedSession
    from pcode.task_worktrees import TaskRecord


@dataclass(frozen=True)
class ChangeEvent:
    run_id: str
    kind: Literal["edit", "commit", "integration", "unscoped"]
    workspace: Path
    common_dir: Path | None = None
    paths: tuple[str, ...] = ()
    base: str | None = None
    head: str | None = None
    task_id: str | None = None
    worker_session_id: str | None = None
    branch: str = ""
    call_id: str = ""


_EVENT = TypeAdapter(ChangeEvent)
_FILE = "change-events.jsonl"
_OID = re.compile(r"[0-9a-f]{40}(?:[0-9a-f]{24})?")
_ERRORS = (OSError, ValueError, RuntimeError)


@dataclass(frozen=True)
class _Run:
    directory: Path
    project: Path
    run_id: str
    prefix: str = ""

    def append(self, event: ChangeEvent) -> None:
        if event.call_id and self.prefix:
            event = replace(event, call_id=self.prefix + event.call_id)
        # One append per record, including from overlapping worker threads.
        with suppress(*_ERRORS):
            if self.directory.is_symlink():
                return
            flags = os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
            fd = os.open(self.directory / _FILE, flags, 0o600)
            try:
                if stat.S_ISREG(os.fstat(fd).st_mode):
                    os.write(fd, _EVENT.dump_json(event) + b"\n")
            finally:
                os.close(fd)


_run: ContextVar[_Run | None] = ContextVar("change_run", default=None)


@contextmanager
def capture(session: SavedSession | None, run_id: str):
    """Shared workers inherit the lead turn; isolated work counts on integration."""
    run = None
    if session and session.info.project and run_id:
        run = _Run(session.directory, Path(session.info.project), run_id)
    with _run.set(run):
        yield


@contextmanager
def worker(call_id: str):
    """Match stream_child_activity's namespacing of nested tool call IDs."""
    run = _run.get()
    if run is not None:
        run = replace(run, prefix=f"{run.prefix}{call_id}:")
    with _run.set(run):
        yield


def read_events(project: Path, session_id: str, run_ids: Collection[str]) -> list[ChangeEvent]:
    """Read only the selected branch's runs, without revisiting old worktrees."""
    from pcode.sessions import read_info, session_root

    if not run_ids or not re.fullmatch(r"[\w-]+", session_id):
        return []
    directory = session_root() / session_id
    path = directory / _FILE
    events = []
    with suppress(*_ERRORS):
        if directory.is_symlink() or (directory / "session.json").is_symlink():
            return []
        info = read_info(directory)
        project = project.resolve()
        if not info.project or Path(info.project) != project or info.forked_from:
            return []
        if path.is_symlink() or not path.is_file():
            return []
        with path.open("rb") as file:
            for line in file:
                with suppress(ValueError):
                    event = _EVENT.validate_json(line, strict=True)
                    if event.run_id in run_ids and _valid(event, project):
                        events.append(event)
    return events


def _valid(event: ChangeEvent, project: Path) -> bool:
    if not event.workspace.is_absolute() or ".." in event.workspace.parts:
        return False
    if event.kind == "unscoped":
        return not (event.paths or event.base or event.head)
    if event.common_dir != project / ".git" or ".git" in event.workspace.parts:
        return False
    if event.kind == "edit":
        return bool(event.paths) and all(
            Path(p).parts
            and not Path(p).is_absolute()
            and not {"..", ".git"}.intersection(Path(p).parts)
            for p in event.paths
        )
    return all(_OID.fullmatch(oid or "") for oid in (event.base, event.head))


def _metadata(file: Path) -> str:
    if not stat.S_ISREG(file.lstat().st_mode) or file.stat().st_size > 8192:
        raise ValueError("Not plain Git metadata")
    return file.read_text().rstrip("\n")


def _locate(run: _Run, cwd: Path, call_id: str = "") -> tuple[ChangeEvent, Path]:
    common = run.project / ".git"
    cwd = cwd.resolve()
    if common.is_symlink() or not common.is_dir():
        raise ValueError("No project checkout")
    for root in (cwd, *cwd.parents):
        dot = root / ".git"
        if dot == common:
            gitdir = common
        elif not dot.exists() and not dot.is_symlink():
            continue
        else:
            prefix, _, target = _metadata(dot).partition(": ")
            gitdir = (root / target).resolve()
            if (
                prefix != "gitdir"
                or gitdir.parent != common / "worktrees"
                or (gitdir / _metadata(gitdir / "commondir")).resolve() != common
                or (gitdir / _metadata(gitdir / "gitdir")).resolve() != dot
            ):
                raise ValueError("Not a registered project worktree")
        head = _metadata(gitdir / "HEAD")
        branch = (
            head.removeprefix("ref: refs/heads/") if head.startswith("ref: refs/heads/") else ""
        )
        return ChangeEvent(
            run.run_id, "unscoped", root, common, branch=branch, call_id=call_id
        ), gitdir
    raise ValueError("No worktree")


def record_edit(path: Path, call_id: str) -> None:
    if run := _run.get():
        with suppress(*_ERRORS):
            real = path.resolve()
            event, _ = _locate(run, real.parent, call_id)
            relative = real.relative_to(event.workspace)
            if ".git" not in relative.parts:
                run.append(replace(event, kind="edit", paths=(str(relative),)))


def record_integration(task: TaskRecord) -> None:
    if (run := _run.get()) and task.head_commit:
        with suppress(*_ERRORS):
            event, _ = _locate(run, Path(task.worktree))
            run.append(
                replace(
                    event,
                    kind="integration",
                    task_id=task.task_id,
                    base=task.base_commit,
                    head=task.head_commit,
                    branch=task.branch,
                )
            )


def _commit_dir(command: str, cwd: Path) -> Path | None:
    """Only literal git commits, optionally following cd/git add with &&."""
    if "commit" not in command or any(c in command for c in "\n`$"):
        return None
    lexer = shlex.shlex(command, posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    words: list[str] = []
    tokens = list(lexer)
    for index, word in enumerate([*tokens, "&&"]):
        if word != "&&":
            if word and word[0] in "();<>|&":
                return None
            words.append(word)
            continue
        if len(words) == 2 and words[0] == "cd":
            cwd /= words[1]
        elif words and words[0] == "git":
            target = cwd
            i = 1
            while i + 1 < len(words) and words[i] in {"-C", "-c"}:
                if words[i] == "-C":
                    target /= words[i + 1]
                i += 2
            if words[i : i + 1] == ["commit"]:
                return target if index == len(tokens) else None
            if words[i : i + 1] != ["add"]:
                return None
        else:
            return None
        words.clear()
    return None


@dataclass(frozen=True)
class CommitReceipt:
    run: _Run
    event: ChangeEvent
    log: Path | None = None
    marker: str = ""

    def finish(self, exit_code: int) -> None:
        # A concurrent job can commit before or after ours. Only the exact
        # reflog entry with our random action proves a transition, even -q.
        with suppress(*_ERRORS):
            if self.log and self.log.is_file() and not self.log.is_symlink():
                with self.log.open("rb") as file:
                    file.seek(max(0, os.fstat(file.fileno()).st_size - 65536))
                    lines = file.read(65536).splitlines()
                for line in lines:
                    meta, _, action = line.partition(b"\t")
                    if not action.startswith(self.marker.encode() + b": "):
                        continue
                    base, head, _ = meta.decode("ascii", "replace").split(" ", 2)
                    if _OID.fullmatch(base) and _OID.fullmatch(head):
                        self.run.append(replace(self.event, kind="commit", base=base, head=head))
                        return
        if exit_code == 0:
            self.run.append(self.event)


def prepare_commit(
    command: str, cwd: Path, env: Mapping[str, str] | None, call_id: str
) -> CommitReceipt | None:
    if not (run := _run.get()):
        return None
    with suppress(*_ERRORS):
        if target := _commit_dir(command, cwd):
            event = ChangeEvent(run.run_id, "unscoped", target.resolve(), call_id=call_id)
            with suppress(*_ERRORS):
                event, gitdir = _locate(run, target, call_id)
                environment = os.environ if env is None else env
                if not {
                    "GIT_REFLOG_ACTION",
                    "GIT_DIR",
                    "GIT_COMMON_DIR",
                    "GIT_WORK_TREE",
                }.intersection(environment):
                    log = gitdir / "logs" / "HEAD"
                    if not log.parent.is_symlink():
                        return CommitReceipt(run, event, log, f"commit (job {uuid4().hex})")
            return CommitReceipt(run, event)
    return None
